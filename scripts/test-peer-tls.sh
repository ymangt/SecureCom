#!/bin/bash
# Run from a clean regenerated dependency build (scripts/build-peer-tls.sh).
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/PeerTLS"
base=PeerTLSInteropTests
archives=${SC_TLS_ARCHIVES:-$root}
export SC_PEER_BIN="${SC_PEER_BIN:-$root}"
mkdir -p "$SC_PEER_BIN"
case ${SC_TEST_SUITE:-0001} in
    0001) profile=(-DSC_M1_FIXTURE) ;;
    0002) profile=(-DSC_SFRAME) ;;
    *) exit 2 ;;
esac
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
sources=("SecureMedia/Approval/ApprovalV3.swift" "SecureMedia/Approval/ApprovalRecord.swift" "$base/PeerHarness.swift" scripts/peer-approval-fixture.swift scripts/peer-tls-endpoint.swift)
for sdk in macosx iphonesimulator iphoneos; do
    lib="$archives/$sdk"
    (cd "$lib" && shasum -a 256 -c archives.sha256)
    case "$sdk" in
        macosx) target="arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version)" ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
    esac
    sdkPath=$(xcrun --sdk "$sdk" --show-sdk-path)
    xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdkPath" -O2 "${profile[@]}" -std=c11 \
        -Wall -Wextra -Werror -I"$lib/public" -c "$base/PeerTLS.c" -o "$SC_PEER_BIN/$sdk.o"
    xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$sdkPath" -O "${profile[@]}" -swift-version 6 \
        -module-cache-path "$root/modules" -import-objc-header "$base/PeerTLS.h" \
        -D PEER_ENDPOINT "${sources[@]}" \
        "$SC_PEER_BIN/$sdk.o" "$lib/libssl.a" "$lib/libcrypto.a" -o "$SC_PEER_BIN/$sdk-peer"
    if [[ "$sdk" != iphoneos ]]; then
        xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sdkPath" -std=c11 -O2 "${profile[@]}" -Wall -Wextra -Werror \
          -I"$base" scripts/peer-tls-smoke.c "$SC_PEER_BIN/$sdk.o" "$lib/libssl.a" "$lib/libcrypto.a" -o "$SC_PEER_BIN/$sdk-cold"
    fi
done
lib="$archives/macosx"
"$SC_PEER_BIN/macosx-cold"
bash scripts/node.sh --test scripts/peer-tls-relay.test.mjs scripts/peer-tls-service.test.mjs
bash scripts/node.sh scripts/peer-tls-interop.mjs "$@"
