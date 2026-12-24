#!/bin/bash
# Run after test-peer-tls.sh to compare the current OpenSSL endpoint with BoringSSL.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
root="$PWD/build/PeerTLS"
base=PeerTLSInteropTests
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
(cd "$root" && shasum -a 256 -c reference.sha256)
(cd "$root/macosx" && shasum -a 256 -c archives.sha256)
cc=(xcrun clang -std=c11 -Wall -Wextra -Werror -O2 -I"$base" -I"$root/reference-source/include")
libs=("$root/reference-lib/libssl.a" "$root/reference-lib/libcrypto.a")
"${cc[@]}" -c scripts/peer-tls-reference.c -o "$root/reference.o"
xcrun swiftc -swift-version 6 -O -D PEER_ENDPOINT -module-cache-path "$root/modules" \
    -import-objc-header "$base/PeerTLS.h" "$base/ApprovalV3.swift" "$base/ApprovalRecord.swift" \
    "$base/PeerHarness.swift" scripts/peer-tls-endpoint.swift "$root/reference.o" "${libs[@]}" \
    -lc++ -o "$root/reference-peer"
"${cc[@]}" -DSC_CROSS_LIBRARY -c scripts/peer-tls-reference.c -o "$root/cross.o"
xcrun clang++ -dynamiclib "$root/cross.o" "${libs[@]}" '-Wl,-exported_symbol,_sc_*' -o "$root/reference.dylib"
xcrun clang -std=c11 -Wall -Wextra -Werror -I"$root/macosx/public" scripts/peer-tls-native.c \
    "$root/macosx/libssl.a" "$root/macosx/libcrypto.a" -o "$root/native"
"$root/native" "$root/reference.dylib"
bash scripts/node.sh scripts/peer-tls-interop.mjs --reference "$@"
