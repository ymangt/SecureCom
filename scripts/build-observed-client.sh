#!/bin/bash
# Standalone independent verifier. This produces no iOS device artifact.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=${1:?private build root}
[[ $work = /* ]] || exit 2
sdk=iphonesimulator
target=arm64-apple-ios27.0-simulator
src="$work/crypto"
fw="$work/rtc/$sdk"
tls="$work/tls/$sdk"
dest="$work/call/$sdk"
p="$work/sdk/DD/Build/Products/Release-$sdk"
maps="$work/sdk/DD/Build/Intermediates.noindex/GeneratedModuleMaps-$sdk"
driver=ProtectedMediaHarness/Integrated
(cd "$fw"; shasum -a 256 -c framework.sha256 >/dev/null)
(cd "$tls"; shasum -a 256 -c archives.sha256)
(cd "$src/$sdk"; shasum -a 256 -c compiled.sha256)
(cd "$dest"; shasum -a 256 -c protected.sha256)
cmp "$fw/LiveKitWebRTC.framework/LiveKitWebRTC" "$p/LiveKitWebRTC.framework/LiveKitWebRTC"
xcrun clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -std=c++20 -DSC_OBSERVER=1 -O2 -fvisibility=hidden -Wall -Wextra -Werror -fobjc-arc \
    -I"$src" -isystem "$src/include" -isystem "$tls/public" \
    -F"$fw" \
    -isystem "$fw/LiveKitWebRTC.framework/Headers" -c "$driver/Observed.mm" -o "$work/Observed.o"
xcrun --sdk "$sdk" swiftc -target "$target" -swift-version 6 -warnings-as-errors \
    -parse-as-library -O -whole-module-optimization -module-cache-path "$work/modules" \
    -I SecureMedia/Native -I "$p" -F "$p" -Xcc -fmodule-map-file="$maps/LKObjCHelpers.modulemap" \
    -Xcc -fmodule-map-file="$maps/CLiveKitProto.modulemap" -I "$dest" -Xlinker -rpath -Xlinker "$p" \
    -framework LiveKitWebRTC -framework RustLiveKitFFI -DSC_OBSERVER \
    "$driver"/{Client,Independent}.swift scripts/peer-approval-fixture.swift SecureMedia/Approval/*.swift \
    "$dest/SecureMedia.o" "$work/Observed.o" "$src/$sdk/PeerTLS.o" \
    "$p"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
    "$src/$sdk/libsframe.a" "$tls/libssl.a" "$tls/libcrypto.a" -lc++ -o "$work/observed-client"
