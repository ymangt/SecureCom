#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$1
shift
[[ $work = /* && $# -gt 0 ]] || exit 2
src="$work/crypto"
for sdk in "$@"; do
    case $sdk in
        iphonesimulator) target=arm64-apple-ios27.0-simulator; platform=simulator ;;
        iphoneos) target=arm64-apple-ios27.0; platform=device ;;
        *) exit 2 ;;
    esac
    fw="$work/rtc/$sdk"
    tls="$work/tls/$sdk"
    (cd "$fw"; shasum -a 256 -c framework.sha256 >/dev/null)
    (cd "$src/$sdk"; shasum -a 256 -c compiled.sha256)
    xcrun clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -std=c++20 -O2 -fvisibility=hidden -Wall -Wextra -Werror -fobjc-arc \
        -I"$src" -isystem "$src/include" -isystem "$tls/public" \
        -F"$fw" \
        -isystem "$fw/LiveKitWebRTC.framework/Headers" \
        -c SecureMedia/Native/Media.mm -o "$src/$sdk/Media.o"
    sender="$work/_source/webrtc/src/out/secure-$platform/obj/sdk/peerconnectionfactory_base_objc/RTCRtpSender.o"
    python3.13 -B scripts/verify-protected-abi.py "$src/$sdk/Media.o" "$sender"
done
