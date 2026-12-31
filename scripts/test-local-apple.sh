#!/bin/bash
# Run the public Apple selection against one committed snapshot. The installed
# app, private SDK, enrollment and audio campaigns have separate checks.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
export SC_BUILD_JOBS=${SC_BUILD_JOBS:-3}
unset SC_TLS_ARCHIVES SC_PEER_BIN SC_TEST_SUITE SC_REUSE_AUDIO_BUILD SC_TEST_FLAGS SC_VARIANT

suite=${1-all}
if [[ $# -gt 1 || ! $suite =~ ^(all|mac-native|mac|native|app)$ ]]; then
    echo "Usage: bash scripts/test-local-apple.sh [all|mac-native|mac|native|app]" >&2
    exit 2
fi
revision=$(git rev-parse --verify HEAD)
state=$(git status --porcelain --untracked-files=all)
if [[ -n $state ]]; then
    echo "Local sign-off checks committed files. For work in progress use scripts/test-public-apple.sh with the affected suite." >&2
    exit 1
fi

# GnuPG needs a short socket path. Fresh outputs also protect any native
# libraries in the development checkout from being replaced by the test build.
work=$(mktemp -d /private/tmp/SCApple.XXXXXXXX)
echo "Checking $suite at $revision with $SC_BUILD_JOBS build workers"
echo "Private workspace and logs in $work"
git archive --format=tar "$revision" | tar -xf - -C "$work"
cd "$work"

if [[ $suite == all || $suite == mac-native || $suite == mac ]]; then
    bash scripts/test-public-apple.sh mac
fi
if [[ $suite == all || $suite == app ]]; then
    bash scripts/test-public-apple.sh app
    bash scripts/test-public-apple.sh capacity
fi
if [[ $suite == all || $suite == mac-native || $suite == native ]]; then
    bash scripts/install-node.sh
    bash scripts/node.sh npm ci --prefix Backend --ignore-scripts --no-audit --no-fund
    bash scripts/test-public-apple.sh native
fi
echo "Passed $suite at $revision"
