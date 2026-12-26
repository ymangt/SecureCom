#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$1
driver=ProtectedMediaHarness/Integrated
[[ $work = /* ]] || exit 2
tls="$work/tls/macosx"
src="$work/crypto/macosx"
(cd "$tls"; shasum -a 256 -c archives.sha256)
(cd "$src"; shasum -a 256 -c compiled.sha256)
xcrun clang -DSC_INSTALL_TEST=1 -std=c11 -O2 -Wall -Wextra -Werror -isystem "$tls/public" \
    "$driver/TLSTests.c" "$src/PeerTLS.o" "$tls/libssl.a" "$tls/libcrypto.a" -o "$work/install-tests"
"$work/install-tests"
xcrun swiftc -O -swift-version 6 -warnings-as-errors -module-cache-path "$work/modules" \
    SecureMedia/Approval/*.swift SecureMedia/Session/{MediaControl,Deployment,ReceiverProgress}.swift "$driver/Controls.swift" -o "$work/controls"
bash scripts/node.sh "$driver/controls.mjs" "$work/controls"
