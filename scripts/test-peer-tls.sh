#!/bin/bash
# Run from a clean regenerated dependency build (scripts/build-peer-tls.sh).
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/PeerTLS"
base=PeerTLSInteropTests
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
sources=("$base/ApprovalV3.swift" "$base/ApprovalRecord.swift" "$base/PeerHarness.swift" scripts/peer-tls-endpoint.swift)
for sdk in macosx iphonesimulator iphoneos; do
    lib="$root/$sdk"
    (cd "$lib" && shasum -a 256 -c archives.sha256)
    case "$sdk" in
        macosx) target="arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version)" ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
    esac
    sdkPath=$(xcrun --sdk "$sdk" --show-sdk-path)
    xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdkPath" -O2 -std=c11 \
        -Wall -Wextra -Werror -I"$lib/public" -c "$base/PeerTLS.c" -o "$root/$sdk.o"
    xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$sdkPath" -O -swift-version 6 \
        -module-cache-path "$root/modules" -import-objc-header "$base/PeerTLS.h" \
        -D PEER_ENDPOINT "${sources[@]}" \
        "$root/$sdk.o" "$lib/libssl.a" "$lib/libcrypto.a" -o "$root/$sdk-peer"
    if [[ "$sdk" != iphoneos ]]; then
        xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdkPath" -std=c11 -O2 -Wall -Wextra -Werror \
          -I"$base" scripts/peer-tls-smoke.c "$root/$sdk.o" "$lib/libssl.a" "$lib/libcrypto.a" -o "$root/$sdk-cold"
    fi
done
lib="$root/macosx"
"$root/macosx-cold"
bash scripts/node.sh --test scripts/peer-tls-relay.test.mjs scripts/peer-tls-service.test.mjs
bash scripts/node.sh scripts/peer-tls-interop.mjs "$@"
