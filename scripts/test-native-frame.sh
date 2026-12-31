#!/bin/bash
# Synthetic stock-bridge characterization. No backend, hardware or enrolled accounts.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 1 && "$1" =~ ^[0-9A-Fa-f-]{36}$ ]] || { echo 'Pass the disposable booted simulator UUID.' >&2; exit 2; }
root="$PWD/build/Phase1B"
artifacts="${FRAME_ARTIFACTS:-$PWD/build/PeerTLS/DD/SourcePackages/artifacts}"
sdk="$artifacts/webrtc-xcframework/LiveKitWebRTC/LiveKitWebRTC.xcframework"
python3 - "$sdk" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for platform, expected in json.load(open("Vendor/dependencies.json"))["frameworks"]["webrtc-xcframework"]["binarySHA256"].items():
    binary = root/platform/"LiveKitWebRTC.framework/LiveKitWebRTC"
    if hashlib.sha256(binary.read_bytes()).hexdigest() != expected:
        raise SystemExit("WebRTC binary does not match the manifest")
    print("Verified WebRTC", platform)
PY
bash scripts/build-frame-peer.sh Observer
for platform in iphoneos iphonesimulator; do
    case "$platform" in
        iphoneos) slice=ios-arm64; target=arm64-apple-ios27.0 ;;
        iphonesimulator) slice=ios-arm64_x86_64-simulator; target=arm64-apple-ios27.0-simulator ;;
    esac
    xcrun --sdk "$platform" clang -isysroot "$(xcrun --sdk "$platform" --show-sdk-path)" \
        -target "$target" -fobjc-arc -F"$sdk/$slice" -framework Foundation -framework LiveKitWebRTC \
        -Wl,-rpath,"$sdk/$slice" -O2 -Wall -Wextra -Werror -o "$root/$platform/native" ProtectedMediaHarness/NativePeer.m
done
# Each mode creates a new peer pair. Clear, late and disabled are deliberate
# controls outside any candidate. They must positively reproduce clear payloads.
for source in A B; do
    echo "Native fixture $source"
    bash scripts/node.sh scripts/synthetic-audio.mjs emit "$source" |
        "$root/observe" "$1" "$root/iphonesimulator/native" \
            clear early parked late disabled wrong altered missing required
done
