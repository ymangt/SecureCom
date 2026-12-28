#!/bin/bash
# Build pinned SDKs first, then trace only first-party Swift compilation.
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

build_sdk() {
    local base="$work/$1" package="$work/$1/client-sdk-swift"
    mkdir -p "$package"
    cp -R Vendor/client-sdk-swift/{Package.swift,Sources} "$package/"
    if [[ "$1" == protected ]]; then
        patch -s -F0 -p1 -d "$package" < SecureMedia/RTC/livekit.patch
        # Keep the pinned XCFrameworks for imports. Nothing links or runs here.
        cp Vendor/client-sdk-swift/Package.swift "$package/"
    fi
    local project=SecureCom.xcodeproj
    if [[ "$1" == protected ]]; then project=Vendor/ProtectedSDK/ProtectedSDK.xcodeproj; fi
    cp "$project/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" "$package/"
    xcrun swift build --package-path "$package" --scratch-path "$base/build" \
        --build-system swiftbuild --force-resolved-versions --triple "$triple" \
        --sdk "$sdk" -c "$configuration" --target LiveKit
}

# Re-entering SwiftPM after CodeQL init can rebuild the entire Debug SDK.
# Import its existing products directly, outside the repository's Xcode 27 project.
compile_module() {
    local name=$1 base="$work/$2" products maps
    shift 2
    products=$(find "$base/build" -type d -path "*/Products/$product-iphoneos/LiveKit.swiftmodule")
    [[ -d "$products" ]] || { echo "Missing or ambiguous LiveKit module for $name" >&2; exit 1; }
    products=${products%/*}
    maps="${products%/Products/*}/Intermediates.noindex/GeneratedModuleMaps-iphoneos"
    echo "Compiling $name ($configuration)"
    xcrun swiftc -parse-as-library -module-name "$name" -target "$triple" -sdk "$sdk" \
        -whole-module-optimization -I "$products" -F "$products" \
        -Xcc "-fmodule-map-file=$maps/CLiveKitProto.modulemap" \
        -Xcc "-fmodule-map-file=$maps/LKObjCHelpers.modulemap" \
        "$@" -c -o "$base/$name.o"
}

if [[ "$stage" != sources ]]; then
    build_sdk stock
    if [[ "$configuration" == release ]]; then build_sdk protected; fi
    touch "$work/ready"
fi
if [[ "$stage" != dependencies ]]; then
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
    compile_module SecureCom stock -swift-version 5 -default-isolation MainActor \
        "${flags[@]}" "$PWD"/SecureCom/*.swift
    if [[ "$configuration" == release ]]; then
        compile_module SecureMedia protected -swift-version 6 -O -I "$PWD/SecureMedia/Native" \
            "$PWD"/SecureMedia/Approval/*.swift "$PWD"/SecureMedia/Session/*.swift
    fi
fi
