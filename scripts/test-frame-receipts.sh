#!/bin/bash
# Run after the stock matrix and both framework builds. Never install the relay.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 1 && "$1" =~ ^[0-9A-Fa-f-]{36}$ ]] || { echo 'Pass the disposable booted simulator UUID.' >&2; exit 2; }
codesign --verify --strict Backend/private/bin/livekit-server
bash scripts/node.sh --test ProtectedMediaHarness/Mandatory/{markers,receipts}.test.mjs
python3 -B ProtectedMediaHarness/Mandatory/verify_rebuild.py
bash scripts/build-frame-receipts.sh
codesign --verify --strict build/Phase1B/mandatory/receipt-server
LC_ALL=C grep -qF SC_LOOPBACK_RECEIPTS build/Phase1B/mandatory/receipt-server
for mode in --sframe-strict --barriers --recovery --jobs --gcm-matrix --probe-iv --transport --signal --sframe --rebuilt --cutoff --disconnects --replacements; do
    bash scripts/node.sh scripts/test-frame-room.mjs "$1" "$mode" --receipts
done
