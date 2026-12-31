#!/bin/bash
# Run build-frame-fixture.sh first. Pass only an explicit disposable simulator ID.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/Phase1B"
base=ProtectedMediaHarness
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
fixture() {
    bash scripts/node.sh scripts/synthetic-audio.mjs emit A
    bash scripts/node.sh scripts/synthetic-audio.mjs emit B
}
if [[ $# -gt 1 || ( $# -eq 1 && ! "$1" =~ ^[a-fA-F0-9-]{36}$ ) ]]; then exit 2; fi
for sdk in macosx iphoneos iphonesimulator; do
    case "$sdk" in
        macosx) target="arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version)" ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
    esac
    dir="$root/$sdk"
    tls="$PWD/build/PeerTLS/$sdk"
    (cd "$dir" && shasum -a 256 -c libraries.sha256)
    (cd "$tls" && shasum -a 256 -c archives.sha256)
    sdkPath=$(xcrun --sdk "$sdk" --show-sdk-path)
    xcrun --sdk "$sdk" clang++ -isysroot "$sdkPath" -target "$target" -std=c++17 -O2 \
        -Wall -Wextra -Werror -isystem "$dir/include" -I"$tls/public" \
        -c "$base/FrameBridge.cpp" -o "$dir/frame.o"
    xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$sdkPath" -O -swift-version 6 \
        -module-cache-path "$root/modules" -import-objc-header "$base/FrameBridge.h" \
        FrameInteropTests/MediaGate.swift "$base/ProtectedMediaHarness.swift" \
        "$dir/frame.o" "$dir/libopus.a" "$dir/libsframe.a" "$tls/libcrypto.a" -lc++ -o "$dir/harness"
    if [[ "$sdk" == macosx ]]; then
        fixture | "$dir/harness"
        for profile in clear liveKit sframe; do
            bash scripts/node.sh scripts/synthetic-audio.mjs emit A | "$dir/harness" "$profile"
        done
    elif [[ "$sdk" == iphonesimulator && $# == 1 ]]; then
        fixture | xcrun simctl spawn "$1" "$dir/harness"
        for profile in clear liveKit sframe; do
            bash scripts/node.sh scripts/synthetic-audio.mjs emit A | xcrun simctl spawn "$1" "$dir/harness" "$profile"
        done
    fi
done
