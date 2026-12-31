#!/bin/bash
# Build the pinned protected SDK first, then trace only first-party Swift compilation.
set -euo pipefail
cd "$(dirname "$0")/../.."
case ${1:-} in
    debug)   configuration=debug; product=Debug ;;
    release) configuration=release; product=Release ;;
    *) echo "Usage: $0 release|debug [dependencies|sources]" >&2; exit 2 ;;
esac
stage=${2:-all}
case "$stage" in
    all)
        work=$(mktemp -d "${TMPDIR:-/tmp}/securecom-codeql.XXXXXXXX")
        trap 'rm -rf "$work"' EXIT ;;
    dependencies|sources)
        work="${RUNNER_TEMP:?}/securecom-codeql-$configuration"
        if [[ "$stage" == dependencies ]]; then
            mkdir "$work"
        elif [[ ! -f "$work/ready" ]]; then
            echo "Missing SDK build for $configuration" >&2
            exit 1
        fi ;;
    *) echo "Unknown Swift analysis stage" >&2; exit 2 ;;
esac
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
triple=arm64-apple-ios26.0

base="$work/protected"
if [[ "$stage" != sources ]]; then
    package="$base/client-sdk-swift"
    mkdir -p "$package"
    cp -R Vendor/client-sdk-swift/{Package.swift,Sources} "$package/"
    patch -s -F0 -p1 -d "$package" < SecureMedia/RTC/livekit.patch
    # Use pinned upstream types for analysis. The release check verifies
    # actual private, patched binaries independently on an iOS 27 build.
    cp Vendor/client-sdk-swift/Package.swift "$package/"
    cp Vendor/ProtectedSDK/ProtectedSDK.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved "$package/"
    xcrun swift build --package-path "$package" --scratch-path "$base/build" \
        --build-system swiftbuild --force-resolved-versions --triple "$triple" \
        --sdk "$sdk" -c "$configuration" --target LiveKit
    touch "$work/ready"
fi
if [[ "$stage" != dependencies ]]; then
    # Re-entering SwiftPM after CodeQL init can rebuild the entire Debug SDK.
    products=$(find "$base/build" -type d -path "*/Products/$product-iphoneos/LiveKit.swiftmodule")
    [[ -d "$products" ]] || { echo "Missing or ambiguous LiveKit module" >&2; exit 1; }
    products=${products%/*}
    maps="${products%/Products/*}/Intermediates.noindex/GeneratedModuleMaps-iphoneos"
    echo "Compiling SecureMedia ($configuration)"
    xcrun swiftc -parse-as-library -module-name SecureMedia -target "$triple" -sdk "$sdk" \
        -whole-module-optimization -I "$products" -F "$products" \
        -Xcc "-fmodule-map-file=$maps/CLiveKitProto.modulemap" \
        -Xcc "-fmodule-map-file=$maps/LKObjCHelpers.modulemap" \
        -swift-version 6 -O -I "$PWD/SecureMedia/Native" -enable-library-evolution \
        -emit-module -emit-module-path "$base/SecureMedia.swiftmodule" \
        -emit-module-interface-path "$base/SecureMedia.swiftinterface" \
        "$PWD"/SecureMedia/Approval/*.swift "$PWD"/SecureMedia/Session/*.swift -c -o "$base/SecureMedia.o"
    # Match the imported public interface. App compilation receives no SDK
    # module paths, native headers, test doubles or packaged binaries.
    mkdir -p "$work/api"
    cp "$base/SecureMedia.swiftinterface" "$work/api/"
    if [[ "$configuration" == debug ]]; then
        flags=(-Onone -D DEBUG -D SC_CONFIG_Debug -D SC_MODE_developer)
    else
        flags=(-O -D SC_CONFIG_Release -D SC_MODE_standard)
    fi
    # Mirror the app's Swift 5, MainActor and approachable concurrency settings.
    for feature in DisableOutwardActorInference GlobalActorIsolatedTypesUsability \
        InferIsolatedConformances InferSendableFromCaptures MemberImportVisibility \
        NonisolatedNonsendingByDefault; do
        flags+=(-enable-upcoming-feature "$feature")
    done
    echo "Compiling SecureCom ($configuration)"
    xcrun swiftc -parse-as-library -module-name SecureCom -target "$triple" -sdk "$sdk" \
        -whole-module-optimization -I "$work/api" -swift-version 5 -default-isolation MainActor \
        "${flags[@]}" "$PWD"/SecureCom/*.swift -c -o "$work/SecureCom.o"
fi
