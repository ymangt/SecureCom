#!/bin/bash
# The public Apple lane uses no app distribution, account, enrollment or microphone.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
case ${1:-} in
    mac|app|native|capacity) suite=$1 ;;
    *) echo "Usage: $0 mac|app|native|capacity" >&2; exit 2 ;;
esac
[[ $# = 1 && $(uname -m) = arm64 ]] || exit 2
export SC_BUILD_JOBS=${SC_BUILD_JOBS:-3}
root=$PWD
mkdir -p build
work=$(mktemp -d "$root/build/PublicApple.XXXXXXXX")
echo "Running $suite with $SC_BUILD_JOBS workers"
if [[ -z ${CI:-} ]]; then echo "Private logs in $work"; fi

run() {
    local label=$1 start=$SECONDS
    shift
    if ! "$@" >"$work/$label.log" 2>&1; then
        echo "Failed $label. Reproduce locally to inspect the log." >&2
        return 1
    fi
    echo "Passed $label in $((SECONDS - start)) seconds"
}
resources() {
    echo "Free disk MiB $(df -m "$work" | awk 'END{print $4}'), memory MiB $(( $(sysctl -n hw.memsize) / 1048576 )), CPUs $(sysctl -n hw.logicalcpu)"
}
resources
run toolchain xcodebuild -version
grep -Fxq 'Xcode 27.3' "$work/toolchain.log"
grep -Fxq 'Build version 27C47' "$work/toolchain.log"
if [[ $suite = mac ]]; then
    run policy bash scripts/check-build-policy.sh
    [[ $(grep -Ec '^(iphoneos|iphonesimulator) (pass|reject) ' "$work/policy.log") = 23 ]]
    [[ $(grep -c 'at preflight (64)' "$work/policy.log") = 2 ]]
    run diagnostics swift test --package-path DiagnosticsMac --scratch-path "$work/mac" --jobs "$SC_BUILD_JOBS"
    python3 -B scripts/apple_checks.py mac "$work/diagnostics.log"
    run release swift build --package-path DiagnosticsMac --scratch-path "$work/mac" --jobs "$SC_BUILD_JOBS" -c release
    resources
    exit
fi

# Do not reuse, enumerate for selection, or shut down a developer's simulators.
runtime=com.apple.CoreSimulator.SimRuntime.iOS-27-2
phone=
small=
dispose() {
    local id failed=0
    for id in "$small" "$phone"; do
        [[ -n $id ]] || continue
        xcrun simctl shutdown "$id" >>"$work/cleanup.log" 2>&1 || failed=1
        xcrun simctl delete "$id" >>"$work/cleanup.log" 2>&1 || failed=1
        xcrun simctl list devices -j >"$work/after.json" || failed=1
        if grep -Fq "$id" "$work/after.json"; then failed=1; fi
    done
    if ((failed)); then echo "Simulator cleanup failed" >&2; exit 1; fi
    echo "Verified disposable simulator cleanup"
}
trap dispose EXIT
trap 'exit 1' INT TERM
create() {
    xcrun simctl create "SecureCom-${work##*/}-$1" "com.apple.CoreSimulator.SimDeviceType.$1" "$runtime"
}
boot_phone() {
    phone=$(create iPhone-17)
    run boot-phone xcrun simctl bootstatus "$phone" -b
    resources
}
if [[ $suite = capacity ]]; then
    boot_phone
    small=$(create iPhone-SE-3rd-generation)
    run boot-small xcrun simctl bootstatus "$small" -b
    run phone-progress xcrun simctl spawn "$phone" launchctl print system
    run small-progress xcrun simctl spawn "$small" launchctl print system
    resources
    echo "Two simulators responsive. Capacity only. No enrollment or media."
    exit
fi
test_scheme() {
    local group=$1 scheme=$2 configuration=$3
    shift 3
    local label=$group-$configuration
    run "$label" sc_xcodebuild -scheme "$scheme" -configuration "$configuration" \
        -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO \
        -collect-test-diagnostics never -destination "id=$phone" -derivedDataPath "$work/dd-$group" \
        ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES "$@" test
    grep -Fq '** TEST SUCCEEDED **' "$work/$label.log"
    python3 -B "$root/scripts/apple_checks.py" "$group" "$work/$label.log"
}
if [[ $suite = app ]]; then
    python3 -B scripts/apple_checks.py stage-app "$work/public"
    boot_phone
    cd "$work/public"
    test_scheme app SecureComChecks Debug
    test_scheme app SecureComChecks Release
    resources
    exit
fi

# Use a clean checkout. The existing native scripts have fixed source and
# output directories. Never replace a previously prepared local dependency.
for dir in build/PeerTLS/{macosx,iphoneos,iphonesimulator,reference-source,reference-lib} build/Phase1B/{macosx,iphoneos,iphonesimulator}; do
    [[ ! -e $dir && ! -L $dir ]] || { echo "Native lane requires a clean checkout" >&2; exit 2; }
done
command -v python3.13 >/dev/null
run openssl bash scripts/build-peer-tls.sh --protected "$work/tls"
for sdk in macosx iphoneos iphonesimulator; do ln -s "$work/tls/$sdk" "build/PeerTLS/$sdk"; done
run reference bash scripts/build-peer-reference.sh
run frames bash scripts/build-frame-fixture.sh
run protected bash scripts/build-protected-crypto.sh "$work"
run controls bash scripts/test-protected-controls.sh "$work"
run shutdown-sanitizers bash scripts/test-protected-gate.sh "$work"
python3 -B scripts/apple_checks.py stage-interop "$work/interop"
ln -s "$root/build/PeerTLS" "$work/interop/libs"
boot_phone
for profile in 0001 0002; do
    export SC_TEST_SUITE=$profile
    run "tls-$profile" bash scripts/test-peer-tls.sh "$phone"
    run "peer-$profile" bash scripts/test-peer-reference.sh "$phone"
done
run fixture bash scripts/test-frame-fixture.sh "$phone"
run vectors bash scripts/test-protected-vectors.sh "$work" "$phone"
cd "$work/interop"
test_scheme peer PeerTLSInteropTests Debug 'PEER_TLS_ROOT=$(SRCROOT)/libs/$(PLATFORM_NAME)'
test_scheme frame FrameInteropTests Debug
resources
