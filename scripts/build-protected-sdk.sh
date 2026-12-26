#!/bin/bash
# Materialize the protected SDK from the app's verified vendor distribution.
# Keep both SwiftPM binary dependencies local. No resolver or SDK fallback.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$1
[[ $work = /* ]] || exit 2
root=$PWD
packages="$root/build/PeerTLS/DD/SourcePackages"
bash scripts/node.sh scripts/release-check.mjs dependencies "$packages"
for platform in iphoneos iphonesimulator; do
    (cd "$work/rtc/$platform"; shasum -a 256 -c framework.sha256 >/dev/null)
done
dest=$(mktemp -d "$work/sdk.XXXXXXXX")
echo "$dest"
mkdir -p "$dest/SecureCom.xcodeproj/xcshareddata/xcschemes" "$dest/Vendor" "$dest/SecureMedia/Approval"
cp SecureCom.xcodeproj/project.xcproj "$dest/SecureCom.xcodeproj/"
cp SecureCom.xcodeproj/xcshareddata/xcschemes/SecureCom.xcscheme "$dest/SecureCom.xcodeproj/xcshareddata/xcschemes/"
mkdir "$dest"/{SecureCom,SecureComTests,PeerTLSInteropTests,FrameInteropTests,SecureComSmokeTests}
sdk="$dest/Vendor/client-sdk-swift"
ffi="$dest/Vendor/livekit-ffi-xcframework"
mkdir "$sdk" "$ffi"
cp -R Vendor/client-sdk-swift/{Package.swift,Sources,LICENSE,NOTICE} "$sdk/"
(cd "$sdk"; patch -F0 -s -p1 < "$root/SecureMedia/RTC/livekit.patch")
cp -R "$packages/checkouts/livekit-ffi-xcframework"/{Package.swift,Sources} "$ffi/"
cp -cR "$packages/artifacts/livekit-ffi-xcframework/RustLiveKitFFI/RustLiveKitFFI.xcframework" "$ffi/"
chmod u+w "$ffi/Package.swift"
python3 - "$ffi/Package.swift" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=p.read_text()
a=s.index('            url: "https://github.com/livekit/')
b=s.index('\n        )',a)
p.write_text(s[:a]+'            path: "RustLiveKitFFI.xcframework"'+s[b:])
PY
xcodebuild -create-xcframework -framework "$work/rtc/iphonesimulator/LiveKitWebRTC.framework" \
    -framework "$work/rtc/iphoneos/LiveKitWebRTC.framework" -output "$sdk/LiveKitWebRTC.xcframework"
for platform in iphonesimulator iphoneos; do
    case $platform in
        iphoneos) destination='generic/platform=iOS' ;;
        iphonesimulator) destination='generic/platform=iOS Simulator' ;;
    esac
    xcodebuild -project "$dest/SecureCom.xcodeproj" -scheme LiveKit -configuration Release \
        -destination "$destination" -derivedDataPath "$dest/DD" -disableAutomaticPackageResolution \
        -skipPackageUpdates ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build >"$dest/$platform.log" 2>&1 || {
        grep -m 12 -E 'failed|error:' "$dest/$platform.log" | cut -c1-350
        exit 1
    }
    cmp "$dest/DD/Build/Products/Release-$platform/LiveKitWebRTC.framework/LiveKitWebRTC" \
        "$work/rtc/$platform/LiveKitWebRTC.framework/LiveKitWebRTC"
done
ln -sfn "$dest" "$work/sdk"
