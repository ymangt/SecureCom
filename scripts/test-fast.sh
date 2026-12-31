#!/bin/bash
# Local fixtures only. No paired apps, microphone, enrollment or provider.
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/node.sh scripts/run-fast.mjs
python3 -B scripts/run-fast.py
