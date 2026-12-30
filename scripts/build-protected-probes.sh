#!/bin/bash
# Test-only SDK. Do not put this product or its module on a package search path.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
work=${1:?private build root}
[[ $work = /* ]] || exit 2
sdk=iphonesimulator
target=arm64-apple-ios27.0-simulator
testdir="$work/sdk-tests"
mkdir -p "$testdir"
p="$testdir/DD/Build/Products/Release-$sdk"
maps="$testdir/DD/Build/Intermediates.noindex/GeneratedModuleMaps-$sdk"
sc_xcodebuild -project "$work/sdk/Vendor/ProtectedSDK/ProtectedSDK.xcodeproj" -scheme ProtectedSDK -configuration Release \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$testdir/DD" -disableAutomaticPackageResolution \
    -skipPackageUpdates ARCHS=arm64 ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO build >"$testdir/build.log" 2>&1 || {
    grep -m 12 -E 'failed|error:' "$testdir/build.log" | cut -c1-320
    exit 1
}
cmp "$p/LiveKitWebRTC.framework/LiveKitWebRTC" "$work/rtc/$sdk/LiveKitWebRTC.framework/LiveKitWebRTC"
src="$work/crypto/$sdk"
tls="$work/tls/$sdk"
driver=ProtectedMediaHarness/Integrated
dest="$testdir/module"
mkdir -p "$dest"
# Link the simulator-only observation wrapper instead of a second Media.o.
fw="$work/rtc/$sdk"
xcrun clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -std=c++20 -DSC_SDK_PROBES=1 -O2 -fvisibility=hidden -Wall -Wextra -Werror -fobjc-arc \
    -I"$work/crypto" -isystem "$work/crypto/include" -isystem "$tls/public" \
    -F"$fw" -isystem "$fw/LiveKitWebRTC.framework/Headers" \
    -c "$driver/Startup.mm" -o "$dest/Startup.o"
flags=(-sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" -swift-version 6 -warnings-as-errors
       -parse-as-library -O -whole-module-optimization -module-cache-path "$testdir/modules" -DSC_SDK_PROBES -package-name client_sdk_swift
       -I SecureMedia/Native -I "$p" -F "$p" -Xcc -fmodule-map-file="$maps/LKObjCHelpers.modulemap"
       -Xcc -fmodule-map-file="$maps/CLiveKitProto.modulemap")
# Swift's file-private actor access stays internal to this disposable copy.
sed 's/^internal import LiveKit$/@testable internal import LiveKit/' SecureMedia/Session/ProtectedAudioCall.swift >"$dest/Probes.swift"
cat "$driver/SDKProbes.swift" >>"$dest/Probes.swift"
others=()
for file in SecureMedia/Session/*.swift; do
    if [[ $file != SecureMedia/Session/ProtectedAudioCall.swift ]]; then others+=("$file"); fi
done
xcrun --sdk "$sdk" swiftc "${flags[@]}" -enable-library-evolution -module-name SecureMedia \
    -emit-module -emit-module-path "$dest/SecureMedia.swiftmodule" -c \
    SecureMedia/Approval/*.swift "${others[@]}" "$dest/Probes.swift" -o "$dest/Probes.o"
xcrun --sdk "$sdk" swiftc "${flags[@]}" -I "$dest" -Xlinker -rpath -Xlinker "$p" \
    -framework LiveKitWebRTC -framework RustLiveKitFFI "$driver/Client.swift" scripts/peer-approval-fixture.swift \
    SecureMedia/Approval/*.swift "$dest/Probes.o" "$src/PeerTLS.o" "$dest/Startup.o" \
    "$p"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
    "$src/libsframe.a" "$tls/libssl.a" "$tls/libcrypto.a" -lc++ -o "$work/sdk-probe-client"
echo "Built isolated simulator SDK probes."
