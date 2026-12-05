#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || "$1" == "$2" ]]; then
    echo "Usage: bash scripts/simulator-smoke.sh JOHN_SIMULATOR_ID MARK_SIMULATOR_ID" >&2
    exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
results=$(mktemp -d "${TMPDIR:-/tmp}/securecom-smoke.XXXXXX")
derived_data=${SECURECOM_TEST_DERIVED_DATA:-"$results/DerivedData"}

echo "Building the smoke test. Results will be in $results"
xcodebuild -quiet -project "$root/SecureCom.xcodeproj" -scheme SecureComChecks \
    -configuration Debug -destination "id=$1" -derivedDataPath "$derived_data" build-for-testing

test_run=$(find "$derived_data/Build/Products" -maxdepth 1 -name 'SecureComChecks*.xctestrun' -print -quit)
if [[ -z "$test_run" ]]; then
    echo "Xcode did not produce a SecureComChecks test run." >&2
    exit 1
fi

run_role() {
    local role=$1 simulator=$2 method=$3
    exec xcodebuild -quiet -xctestrun "$test_run" -destination "id=$simulator" \
        -parallel-testing-enabled NO -only-testing:"SecureComSmokeTests/TwoSimulatorCallTests/$method" \
        -resultBundlePath "$results/$role.xcresult" test-without-building >"$results/$role.log" 2>&1
}

run_role Mark "$2" testMarkSeesLockedRoomAndApproves &
mark_pid=$!
run_role John "$1" testJohnStartsAndEndsCall &
john_pid=$!
trap 'kill "$mark_pid" "$john_pid" 2>/dev/null || true; exit 130' INT TERM

status=0
wait "$john_pid" || status=1
wait "$mark_pid" || status=1
if [[ $status -ne 0 ]]; then
    echo "Simulator smoke test failed. See the test logs and results in $results" >&2
    exit "$status"
fi
echo "Both simulator roles passed. Results are in $results"
