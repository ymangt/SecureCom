#!/bin/bash
# Test reference packets on macOS or the pinned SDK with two no-device clients.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
if [[ $# == 1 && "$1" == --forward ]]; then
    codesign --verify --strict Backend/private/bin/livekit-server
    bash scripts/build-frame-peer.sh Forwarding
    exec bash scripts/node.sh scripts/test-frame-room.mjs --forward
fi
[[ $# == 1 && "$1" =~ ^[0-9A-Fa-f-]{36}$ ]] || { echo 'Pass the disposable booted simulator UUID.' >&2; exit 2; }
root="$PWD/build/Phase1B"
dd="$PWD/build/PeerTLS/DD"
mkdir -p "$root"
xcodebuild -project Vendor/ProtectedSDK/ProtectedSDK.xcodeproj -scheme ProtectedSDK -configuration Release \
    -clonedSourcePackagesDirPath "$dd/SourcePackages" -onlyUsePackageVersionsFromResolvedFile \
    -derivedDataPath "$dd" -destination "id=$1" -disableAutomaticPackageResolution \
    CODE_SIGNING_ALLOWED=NO build >"$root/room-build.log" 2>&1
bash scripts/node.sh scripts/release-check.mjs dependencies "$dd/SourcePackages"
codesign --verify --strict Backend/private/bin/livekit-server
dir="$dd/Build/Products/Release-iphonesimulator"
sdk="$dd/SourcePackages/artifacts"
maps="$dd/Build/Intermediates.noindex/GeneratedModuleMaps-iphonesimulator"
rtc="$sdk/webrtc-xcframework/LiveKitWebRTC/LiveKitWebRTC.xcframework/ios-arm64_x86_64-simulator"
ffi="$sdk/livekit-ffi-xcframework/RustLiveKitFFI/RustLiveKitFFI.xcframework/ios-arm64_x86_64-simulator"
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target arm64-apple-ios27.0-simulator -swift-version 6 -parse-as-library -O \
    -I"$dir" -F"$rtc" -F"$ffi" -module-cache-path "$root/modules" \
    -Xcc -fmodule-map-file="$maps/LKObjCHelpers.modulemap" -Xcc -fmodule-map-file="$maps/CLiveKitProto.modulemap" \
    -Xlinker -rpath -Xlinker "$rtc" -Xlinker -rpath -Xlinker "$ffi" \
    -framework LiveKitWebRTC -framework RustLiveKitFFI \
    "$dir"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
    ProtectedMediaHarness/RoomPeer.swift -o "$root/room"
bash scripts/node.sh scripts/test-frame-room.mjs "$1"
