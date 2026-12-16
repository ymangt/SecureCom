#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || "$1" == "$2" ]]; then
    echo "Usage: bash scripts/simulator-smoke.sh JOHN_SIMULATOR_ID MARK_SIMULATOR_ID" >&2
    exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
results=$(mktemp -d "${TMPDIR:-/tmp}/securecom-smoke.XXXXXX")
derived_data=${SECURECOM_TEST_DERIVED_DATA:-"$results/DerivedData"}
export TEST_RUNNER_SECURECOM_SMOKE_DIR="$results"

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

remove_test_runners() {
    local runner_bundle_id=com.ymangt.SecureCom.SmokeTests.xctrunner
    local simulator failed=0
    for simulator in "$@"; do
        if xcrun simctl get_app_container "$simulator" "$runner_bundle_id" app >/dev/null 2>&1; then
            if ! xcrun simctl uninstall "$simulator" "$runner_bundle_id"; then
                echo "Could not remove the smoke-test runner from simulator $simulator" >&2
                failed=1
            fi
        fi
    done
    return "$failed"
}

trap 'remove_test_runners "$@"' EXIT
run_role Mark "$2" testMarkSeesLockedRoomAndApproves &
mark_pid=$!
run_role John "$1" testJohnStartsAndEndsCall &
john_pid=$!
trap 'kill "$mark_pid" "$john_pid" 2>/dev/null || true; wait "$mark_pid" "$john_pid" 2>/dev/null || true; exit 130' INT TERM

status=0
wait "$john_pid" || status=1
wait "$mark_pid" || status=1
trap - EXIT
remove_test_runners "$@" || status=1
if [[ $status -ne 0 ]]; then
    echo "Simulator smoke test failed. See the test logs and results in $results" >&2
    exit "$status"
fi
deadline=$((SECONDS + 15))
until counts=$(node "$root/Backend/demo-status.mjs") && [[ "$counts" == "Rooms: 0 | Participants: 0 | Active microphones: 0" ]]; do
    if (( SECONDS >= deadline )); then
        echo "Media cleanup not confirmed after hang-up. $counts" >&2
        exit 1
    fi
    sleep 0.5
done
echo "$counts"
echo "Both simulator roles passed. Results are in $results"
