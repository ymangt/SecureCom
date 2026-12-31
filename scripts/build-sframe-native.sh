#!/bin/bash
# Native WebRTC hooks are declared upstream but omitted from the XCFramework headers.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/Phase1B"
w="$root/mandatory"
mkdir -p "$w"
check() { echo "$1  $2" | shasum -a 256 -c -; }
fetch() {
    if [[ ! -s "$2" ]]; then
        curl --proto '=https' --proto-redir '=https' --retry 2 -fLsS "$1" -o "$2.part"
        mv "$2.part" "$2"
    fi
    check "$3" "$2"
}
rtc=7c1a802ab4e0d74f28ee997678346b3e753ef42a
sf=6a37f061f4eda0c6594c91ecf99b5ff498c8c124
fetch "https://codeload.github.com/livekit/libwebrtc/tar.gz/$rtc" "$w/rtc.tar.gz" \
    0bc9115936e1e88e8065f80eadd0940d7c32ea7c1d84c1edbf2900e719665718
fetch https://codeload.github.com/abseil/abseil-cpp/tar.gz/refs/tags/20260107.0 "$w/absl.tar.gz" \
    4c124408da902be896a2f368042729655709db5e3004ec99f57e3e14439bc1b2
check 91528ae4a8dbb2c39915b5335d8d382d4daa8e41961da20341955992090dc388 "$root/cisco.tar.gz"
src=$(mktemp -d "$w/source.XXXXXXXX")
tar xzf "$w/rtc.tar.gz" -C "$src" "libwebrtc-$rtc/api" "libwebrtc-$rtc/rtc_base" \
    "libwebrtc-$rtc/sdk/objc/api/peerconnection/RTCRtpSender+Native.h" \
    "libwebrtc-$rtc/sdk/objc/api/peerconnection/RTCRtpReceiver+Native.h" \
    "libwebrtc-$rtc/LICENSE" "libwebrtc-$rtc/PATENTS"
tar xzf "$w/absl.tar.gz" -C "$src"
tar xzf "$root/cisco.tar.gz" -C "$src"
sed 's/@SFRAME_CXX_NAMESPACE@/sframe/g' "$src/sframe-$sf/cmake/namespace.h.in" >"$src/namespace.h"
bash scripts/node.sh scripts/release-check.mjs dependencies build/PeerTLS/DD/SourcePackages
fw="$PWD/build/PeerTLS/DD/SourcePackages/artifacts/webrtc-xcframework/LiveKitWebRTC/LiveKitWebRTC.xcframework"
for platform in macosx iphoneos iphonesimulator; do
    case "$platform" in
        macosx) target="arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version)" ;;
        iphoneos) target=arm64-apple-ios27.0; slice=ios-arm64 ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator; slice=ios-arm64_x86_64-simulator ;;
    esac
    tls="$PWD/build/PeerTLS/$platform"
    (cd "$tls" && shasum -a 256 -c archives.sha256)
    dest="$src/$platform"
    mkdir -p "$dest"
    flags=(-target "$target" -isysroot "$(xcrun --sdk "$platform" --show-sdk-path)" -std=c++20 -O2
        -I"$src" -isystem "$src/sframe-$sf/include" -isystem "$tls/public" -DOPENSSL_3)
    # C++20 std::span differs from the C++17 codec fixture's gsl-lite types.
    (cd "$dest"; xcrun clang++ "${flags[@]}" -c "$src/sframe-$sf"/src/*.cpp; xcrun ar rcs libsframe.a ./*.o)
    if [[ "$platform" != macosx ]]; then
        for flavor in gate gcm clear; do
        case "$flavor" in
            gate) define=-DSC_PROTECTED ;;
            gcm) define=-DSC_GCM_REFERENCE ;;
            clear) define=-DSC_CLEAR_CONTROL ;;
        esac
        xcrun clang++ "${flags[@]}" "$define" -Wall -Wextra -Werror -fobjc-arc \
            -isystem "$src/abseil-cpp-20260107.0" -isystem "$src/libwebrtc-$rtc" \
            -isystem "$src/libwebrtc-$rtc/sdk/objc/api/peerconnection" \
            -F"$fw/$slice" -isystem "$fw/$slice/LiveKitWebRTC.framework/Headers" \
            -c ProtectedMediaHarness/Mandatory/NativeGate.mm -o "$dest/$flavor.o"
        done
        (cd "$root/$platform"; shasum -a 256 -c libraries.sha256 >/dev/null)
        xcrun clang++ "${flags[@]}" -isystem "$root/$platform/include" \
            -c ProtectedMediaHarness/FrameBridge.cpp -o "$dest/reference.o"
    fi
    (cd "$dest"; shasum -a 256 libsframe.a *.o > compiled.sha256)
done
ln -sfn "$src" "$w/objects"
