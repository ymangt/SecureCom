#!/bin/bash
# Run after test-peer-tls.sh to compare the current OpenSSL endpoint with BoringSSL.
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
(cd "$root" && shasum -a 256 -c reference.sha256)
(cd "$archives/macosx" && shasum -a 256 -c archives.sha256)
cc=(xcrun clang -std=c11 -Wall -Wextra -Werror -O2 "${profile[@]}" -I"$base" -I"$root/reference-source/include")
libs=("$root/reference-lib/libssl.a" "$root/reference-lib/libcrypto.a")
"${cc[@]}" -c scripts/peer-tls-reference.c -o "$SC_PEER_BIN/reference.o"
xcrun swiftc -swift-version 6 -O "${profile[@]}" -D PEER_ENDPOINT -module-cache-path "$root/modules" \
    -import-objc-header "$base/PeerTLS.h" "SecureMedia/Approval/ApprovalV3.swift" "SecureMedia/Approval/ApprovalRecord.swift" \
    "$base/PeerHarness.swift" scripts/peer-approval-fixture.swift scripts/peer-tls-endpoint.swift "$SC_PEER_BIN/reference.o" "${libs[@]}" \
    -lc++ -o "$SC_PEER_BIN/reference-peer"
"${cc[@]}" -DSC_CROSS_LIBRARY -c scripts/peer-tls-reference.c -o "$SC_PEER_BIN/cross.o"
xcrun clang++ -dynamiclib "$SC_PEER_BIN/cross.o" "${libs[@]}" '-Wl,-exported_symbol,_sc_*' -o "$SC_PEER_BIN/reference.dylib"
xcrun clang -std=c11 -Wall -Wextra -Werror "${profile[@]}" -I"$archives/macosx/public" scripts/peer-tls-native.c \
    "$archives/macosx/libssl.a" "$archives/macosx/libcrypto.a" -o "$SC_PEER_BIN/native"
"$SC_PEER_BIN/native" "$SC_PEER_BIN/reference.dylib"
bash scripts/node.sh scripts/peer-tls-interop.mjs --reference "$@"
