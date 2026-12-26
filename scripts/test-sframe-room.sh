#!/bin/bash
# Run the stock comparison first for the pinned Release SwiftPM inputs.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 1 && "$1" =~ ^[0-9A-Fa-f-]{36}$ ]] || { echo 'Pass the disposable booted simulator UUID.' >&2; exit 2; }
unset OPENSSL_CONF OPENSSL_MODULES OPENSSL_ENGINES
codesign --verify --strict Backend/private/bin/livekit-server
bash scripts/build-sframe-native.sh
bash scripts/test-sframe-gate.sh
bash scripts/node.sh --test ProtectedMediaHarness/Mandatory/{markers,receipts}.test.mjs
for sdk in iphonesimulator iphoneos; do
    bash scripts/build-sframe-sdk.sh "$sdk"
done
bash scripts/link-sframe-room.sh iphonesimulator iphoneos
bash scripts/node.sh scripts/test-frame-room.mjs "$1" --sframe
for variant in --instrumented --gcm-control --clear-control; do
    bash scripts/link-sframe-room.sh "$variant" iphonesimulator iphoneos
done
for mode in --sframe-strict --barriers --recovery --jobs --gcm-matrix --probe-iv --transport --compare; do
    bash scripts/node.sh scripts/test-frame-room.mjs "$1" "$mode"
done
