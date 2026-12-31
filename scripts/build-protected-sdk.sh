#!/bin/bash
# Resolve the independent host's locked dependencies, verify both upstream
# slices, then build a local-only graph with the protected WebRTC slices.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
work=$1
[[ $work = /* ]] || exit 2
root=$PWD
packages="$work/SourcePackages"
host=Vendor/ProtectedSDK
project=ProtectedSDK.xcodeproj
xcodebuild -resolvePackageDependencies -project "$host/$project" -scheme ProtectedSDK \
    -clonedSourcePackagesDirPath "$packages" -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates
bash scripts/node.sh scripts/sdk-dependencies.mjs "$packages"
for platform in iphoneos iphonesimulator; do
    (cd "$work/rtc/$platform"; shasum -a 256 -c framework.sha256 >/dev/null)
done
dest=$(mktemp -d "$work/sdk.XXXXXXXX")
echo "$dest"
mkdir -p "$dest/$host/$project/xcshareddata/xcschemes" "$dest/$host/Sources"
cp "$host/$project/project.xcproj" "$dest/$host/$project/"
cp "$host/$project/xcshareddata/xcschemes/ProtectedSDK.xcscheme" "$dest/$host/$project/xcshareddata/xcschemes/"
cp "$host/Sources/Host.swift" "$dest/$host/Sources/"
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
    sc_xcodebuild -project "$dest/$host/$project" -scheme ProtectedSDK -configuration Release \
        -destination "$destination" -derivedDataPath "$dest/DD" -disableAutomaticPackageResolution \
        -skipPackageUpdates ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build >"$dest/$platform.log" 2>&1 || {
        grep -m 12 -E 'failed|error:' "$dest/$platform.log" | cut -c1-350
        exit 1
    }
    cmp "$dest/DD/Build/Products/Release-$platform/LiveKitWebRTC.framework/LiveKitWebRTC" \
        "$work/rtc/$platform/LiveKitWebRTC.framework/LiveKitWebRTC"
done
ln -sfn "$dest" "$work/sdk"
