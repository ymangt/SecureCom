#!/bin/bash
# Produce a private, unsigned integration drop. Only the three XCFrameworks
# and third-party notices in Distribution belong to it. No simulator tools.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root=$PWD
work=${1:?private build root}
[[ $work = /* ]] || exit 2
dest=$(mktemp -d "$work/dist.XXXXXXXX")
echo "$dest"
out="$dest/Distribution"
mkdir -p "$out/Notices"
packages="$work/SourcePackages"
bash scripts/node.sh scripts/sdk-dependencies.mjs "$packages"
cp Vendor/client-sdk-swift/LICENSE "$out/Notices/LiveKit-Swift.txt"
cp Vendor/client-sdk-swift/NOTICE "$out/Notices/LiveKit-Swift-NOTICE.txt"
cp "$packages/checkouts/livekit-ffi-xcframework/LICENSE" "$out/Notices/LiveKit-FFI.txt"
cp "$work/tls/iphoneos/LICENSE.txt" "$out/Notices/OpenSSL.txt"
cp "$work/crypto/LICENSE" "$out/Notices/SFrame.txt"
(
    export DEPOT_TOOLS_DIR="$work/_source/depot_tools" DEPOT_TOOLS_UPDATE=0 HOME="$work/home"
    export PATH="$DEPOT_TOOLS_DIR:$PATH"
    cd "$work/_source/webrtc/src"
    python3.13 -B tools_webrtc/libs/generate_licenses.py --target //sdk:framework_objc "$dest/" \
        out/secure-simulator out/secure-device >"$dest/notice.log" 2>&1
    cp "$dest/LICENSE.md" "$out/Notices/WebRTC.md"
    cp PATENTS "$out/Notices/WebRTC-PATENTS.txt"
)
for sdk in iphonesimulator iphoneos; do
    case "$sdk" in
        iphoneos) target=arm64-apple-ios27.0; arch=arm64-apple-ios ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator; arch=arm64-apple-ios-simulator ;;
    esac
    p="$work/sdk/DD/Build/Products/Release-$sdk"
    obj="$work/crypto/$sdk"
    tls="$work/tls/$sdk"
    lib="$work/call/$sdk"
    fw="$dest/$sdk/SecureMedia.framework"
    (cd "$lib"; shasum -a 256 -c protected.sha256)
    (cd "$tls"; shasum -a 256 -c archives.sha256)
    (cd "$obj"; shasum -a 256 -c compiled.sha256)
    (cd "$work/rtc/$sdk"; shasum -a 256 -c framework.sha256 >/dev/null)
    cmp "$work/rtc/$sdk/LiveKitWebRTC.framework/LiveKitWebRTC" "$p/LiveKitWebRTC.framework/LiveKitWebRTC"
    mkdir -p "$fw/Modules/SecureMedia.swiftmodule"
    cp "$lib/SecureMedia.swiftinterface" "$fw/Modules/SecureMedia.swiftmodule/$arch.swiftinterface"
    cp "$p/LiveKit_LiveKit.bundle/PrivacyInfo.xcprivacy" "$fw/"
    python3 - "$p/LiveKitWebRTC.framework/Info.plist" "$fw/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],'rb') as f: info=plistlib.load(f)
info={k:v for k,v in info.items() if k.startswith('DT') or k in ('CFBundleSupportedPlatforms','UIDeviceFamily')}
info.update(CFBundleDevelopmentRegion='en', CFBundleExecutable='SecureMedia',
    CFBundleIdentifier='app.securecom.SecureMedia', CFBundleInfoDictionaryVersion='6.0',
    CFBundleName='SecureMedia', CFBundlePackageType='FMWK', CFBundleShortVersionString='0.5.0',
    CFBundleVersion='1', MinimumOSVersion='27.0')
with open(sys.argv[2],'wb') as f: plistlib.dump(info,f,fmt=plistlib.FMT_BINARY)
PY
    # Use only the Swift module's public definitions. Hiding the bundled SDK
    # and the C, C++ and Objective-C bridge avoids crypto interposition.
    nm -mgU "$lib/SecureMedia.o" | awk '!/private external/ && / external /{print $NF}' |
        LC_ALL=C sort -u >"$dest/$sdk.exports"
    test -s "$dest/$sdk.exports"
    if grep -v '11SecureMedia' "$dest/$sdk.exports"; then exit 1; fi
    # Compact Objective-C stubs avoid unstable pointer ordering seen in
    # repeated links of the same arm64 inputs with Xcode 27C47.
    xcrun --sdk "$sdk" swiftc -target "$target" -F "$p" -emit-library -Xlinker -install_name \
        -Xlinker @rpath/SecureMedia.framework/SecureMedia -Xlinker -dead_strip -Xlinker -S -Xlinker -x \
        -Xlinker -reproducible -Xlinker -objc_stubs_small \
        -Xlinker -map -Xlinker "$dest/$sdk.linkmap" -Xlinker -exported_symbols_list -Xlinker "$dest/$sdk.exports" \
        -framework LiveKitWebRTC -framework RustLiveKitFFI "$lib/SecureMedia.o" "$obj/PeerTLS.o" "$obj/Media.o" \
        "$p"/{LKObjCHelpers,LiveKit,LiveKitFFI,CLiveKitProto,LiveKitNanopb}.o \
        "$obj/libsframe.a" "$tls/libssl.a" "$tls/libcrypto.a" -lc++ -o "$fw/SecureMedia"
    nm -gjU "$fw/SecureMedia" | LC_ALL=C sort -u | cmp - "$dest/$sdk.exports"
done
xcodebuild -create-xcframework -framework "$dest/iphoneos/SecureMedia.framework" \
    -framework "$dest/iphonesimulator/SecureMedia.framework" -output "$out/SecureMedia.xcframework"
for dep in LiveKitWebRTC RustLiveKitFFI; do
    xcodebuild -create-xcframework \
        -framework "$work/sdk/DD/Build/Products/Release-iphoneos/$dep.framework" \
        -framework "$work/sdk/DD/Build/Products/Release-iphonesimulator/$dep.framework" \
        -output "$out/$dep.xcframework"
done
# xcodebuild can emit the same slices in either order. Keep the archive
# reproducible while retaining each slice and all generated fields.
python3 - "$out" <<'PY'
from pathlib import Path
import plistlib, sys
for path in Path(sys.argv[1]).glob("*.xcframework/Info.plist"):
    info=plistlib.loads(path.read_bytes())
    info["AvailableLibraries"].sort(key=lambda item:item["LibraryIdentifier"])
    path.write_bytes(plistlib.dumps(info))
PY
for sdk in iphonesimulator iphoneos; do
    case "$sdk" in
        iphoneos) target=arm64-apple-ios27.0; slice=ios-arm64; input=(ProtectedMediaHarness/Integrated/Consumer.swift) ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator; slice=ios-arm64-simulator
            input=(-DSC_PACKAGE ProtectedMediaHarness/Integrated/Client.swift scripts/peer-approval-fixture.swift SecureMedia/Approval/*.swift) ;;
    esac
    flags=()
    for dep in SecureMedia LiveKitWebRTC RustLiveKitFFI; do
        variant="$slice"
        if [[ $dep == RustLiveKitFFI && $sdk == iphonesimulator ]]; then variant=ios-arm64_x86_64-simulator; fi
        dir="Distribution/$dep.xcframework/$variant"
        test -f "$dest/$dir/$dep.framework/$dep"
        flags+=(-Xlinker -rpath -Xlinker "@executable_path/$dir")
    done
    # No SDK module paths, bridging header, raw archives, client-specific
    # exports or fallback framework search paths at the consumer boundary.
    xcrun --sdk "$sdk" swiftc -target "$target" -swift-version 6 -warnings-as-errors \
        -parse-as-library -O -whole-module-optimization -module-cache-path "$dest/cache" \
        -F "$out/SecureMedia.xcframework/$slice" -framework SecureMedia "${flags[@]}" \
        "${input[@]}" -o "$dest/consumer-$sdk"
done
(cd "$out"; find . -type f | LC_ALL=C sort | while read -r name; do shasum -a 256 "$name";done >"$dest/contents.sha256")
ln -sfn "$dest" "$work/shipment"
