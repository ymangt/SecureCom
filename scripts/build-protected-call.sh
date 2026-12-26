#!/bin/bash
# Optimized library and a separately linked, simulator-only exercise client.
set -euo pipefail
umask 077
export ZERO_AR_DATE=1
cd "$(dirname "$0")/.."
work=$1
shift
[[ $work = /* && $# -gt 0 ]] || exit 2
bash scripts/build-protected-native.sh "$work" "$@"
for sdk in "$@"; do
    case "$sdk" in
        iphoneos) target=arm64-apple-ios27.0 ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        *) exit 2 ;;
    esac
    obj="$work/crypto/$sdk"
    tls="$work/tls/$sdk"
    p="$work/sdk/DD/Build/Products/Release-$sdk"
    cmp "$p/LiveKitWebRTC.framework/LiveKitWebRTC" "$work/rtc/$sdk/LiveKitWebRTC.framework/LiveKitWebRTC"
    maps="$work/sdk/DD/Build/Intermediates.noindex/GeneratedModuleMaps-$sdk"
    dest="$work/call/$sdk"
    mkdir -p "$dest"
    flags=(-sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" -swift-version 6 -warnings-as-errors
        -parse-as-library -O -whole-module-optimization -module-cache-path "$work/modules"
        -I SecureMedia/Native -I "$p" -F "$p"
        -Xcc -fmodule-map-file="$maps/LKObjCHelpers.modulemap" -Xcc -fmodule-map-file="$maps/CLiveKitProto.modulemap")
    xcrun --sdk "$sdk" swiftc "${flags[@]}" -enable-library-evolution \
        -emit-module-interface-path "$dest/SecureMedia.swiftinterface" -module-name SecureMedia -emit-module -emit-module-path "$dest/SecureMedia.swiftmodule" \
        -c SecureMedia/Approval/*.swift SecureMedia/Session/*.swift -o "$dest/SecureMedia.o"
    xcrun ar rcs "$dest/libSecureMedia.a" "$dest/SecureMedia.o" "$obj/PeerTLS.o" "$obj/Media.o"
    (cd "$dest"; shasum -a 256 libSecureMedia.a SecureMedia.swiftmodule SecureMedia.swiftinterface SecureMedia.o > protected.sha256)
    echo "Compiled protected call library for $sdk"
    if [[ $sdk == iphonesimulator && -f ProtectedMediaHarness/Integrated/Client.swift ]]; then
        xcrun --sdk "$sdk" swiftc "${flags[@]}" -I "$dest" -Xlinker -rpath -Xlinker "$p" \
            -framework LiveKitWebRTC -framework RustLiveKitFFI \
            ProtectedMediaHarness/Integrated/Client.swift scripts/peer-approval-fixture.swift \
            SecureMedia/Approval/*.swift "$dest/libSecureMedia.a" \
            "$p"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
            "$obj/libsframe.a" "$tls/libssl.a" "$tls/libcrypto.a" -lc++ -o "$work/protected-client"
    fi
done
