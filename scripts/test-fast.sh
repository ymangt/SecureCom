#!/bin/bash
# Local fixtures only. No paired apps, microphone, enrollment or provider.
set -euo pipefail
cd "$(dirname "$0")/.."
SC_TEST_SUITE=0001 bash scripts/node.sh --test Backend/test.mjs Backend/service-v3.test.mjs DiagnosticsCollector/runtime.test.mjs scripts/phone-readiness.test.mjs \
  scripts/release-acceptance.test.mjs scripts/synthetic-audio.test.mjs scripts/diagnostic-score.test.mjs scripts/diagnostic-attempt.test.mjs scripts/initial-audio.test.mjs \
  ProtectedMediaHarness/Mandatory/{markers,receipts}.test.mjs ProtectedMediaHarness/Integrated/ledger.test.mjs \
  scripts/peer-tls-relay.test.mjs scripts/peer-tls-service.test.mjs
# Run the same relay and service checks with the signed SFrame profile.
SC_TEST_SUITE=0002 bash scripts/node.sh --test scripts/peer-tls-relay.test.mjs scripts/peer-tls-service.test.mjs
# Exclude the collector's opt-in simulator and live service tests. Node exits
# successfully on an empty selection. Check the actual number passed, too.
bash scripts/node.sh --test --test-reporter=tap \
  --test-name-pattern='Mac observations|pause cannot|Live windows|observer shares|rejoin time|performance rows|CPU windows|standard launch uses|retired simulator builds|installed Debug sessions|ready crossing|screen quality|recovery order' \
  DiagnosticsCollector/test.mjs | awk '
    { print }
    /^# tests / { total=$3 }
    /^# pass / { passed=$3 }
    END {
      if (total!=14 || passed!=14) {
        print "Expected all 14 offline collector checks to run and pass" > "/dev/stderr"
        exit 1
      }
    }'
python3 -B scripts/test_release_regression.py
