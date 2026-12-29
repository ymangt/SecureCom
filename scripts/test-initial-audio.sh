#!/bin/bash
# Simulator-only application checks. No installed profiles, no PCM fixtures.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
case ${SC_REUSE_AUDIO_BUILD:-0} in
    0|1) ;;
    *) echo "SC_REUSE_AUDIO_BUILD must be 0 or 1" >&2; exit 64 ;;
esac
if [[ $# != 1 || ! $1 =~ ^--(denied-only|microphone|microphone-reversed|monitor-smoke|monitor-faults|monitor-startup|sustained)$ ]]; then
    echo "Usage: bash scripts/test-initial-audio.sh --denied-only | --microphone | --microphone-reversed | --monitor-smoke | --monitor-faults | --monitor-startup | --sustained" >&2
    echo "Only --microphone and --microphone-reversed permit short local calls with the Mac microphone and speakers." >&2
    exit 2
fi
bash scripts/node.sh --version >/dev/null
/usr/bin/python3 -B scripts/protected-app.py check
mkdir -p build
work=$(mktemp -d "$(pwd -P)/build/AudioSetup.XXXXXXXX")
echo "Private application results in $work"
cleanup() {
    local status=$? slot device name
    trap - EXIT
    set +e
    for slot in A B; do
        [[ -s "$work/sim$slot" ]] || continue
        device=$(cat "$work/sim$slot")
        [[ "$device" =~ ^[A-F0-9-]{36}$ ]] || { status=1; continue; }
        name=$(/usr/libexec/PlistBuddy -c 'Print :name' \
            "$HOME/Library/Developer/CoreSimulator/Devices/$device/device.plist")
        if [[ "$name" == "SecureCom-${work##*/}-sim$slot" ]]; then
            xcrun simctl shutdown "$device" >/dev/null 2>&1
            xcrun simctl delete "$device" || status=1
        else
            echo "Unexpected simulator identity. Leaving it alone." >&2
            status=1
        fi
    done
    # Registration material and any XCTest setup screenshots are disposable.
    if [[ "$work" = "$(pwd -P)"/build/AudioSetup.???????? && ! -L "$work" ]]; then
        rm -rf -- "$work/isolated" "$work"/developer-enroll-* "$work"/developer-compare-* || status=1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

cache() { /usr/bin/python3 -B scripts/audio_build_cache.py "$1" "$work"; }
if [[ ${SC_REUSE_AUDIO_BUILD:-0} == 1 ]]; then cache prepare; fi
echo "Provisioning disposable pair at ${SECONDS}s"
for slot in A B; do
    kind=iPhone-17
    if [[ "$slot" == B ]]; then kind=iPhone-SE-3rd-generation; fi
    xcrun simctl create "SecureCom-${work##*/}-sim$slot" "com.apple.CoreSimulator.SimDeviceType.$kind" \
        com.apple.CoreSimulator.SimRuntime.iOS-27-2 >"$work/sim$slot"
    xcrun simctl bootstatus "$(cat "$work/sim$slot")" -b >"$work/initial-boot-$slot.log"
    # Finish first-boot provisioning separately before UI enrollment. Cold
    # calls still reboot both enrolled devices together with no warm-up.
    if [[ $slot = A ]]; then xcrun simctl shutdown "$(cat "$work/simA")"; fi
done
xcrun simctl bootstatus "$(cat "$work/simA")" -b >"$work/return-boot-A.log"
dd="$work/ui-developer"
app="$dd/Build/Products/Debug-iphonesimulator/SecureCom.app"
build_suite() {
    sc_xcodebuild -project SecureCom.xcodeproj -scheme "$1" -configuration Debug \
        -derivedDataPath "$dd" SC_VARIANT=developer -disableAutomaticPackageResolution -skipPackageUpdates \
        -destination "id=$(cat "$work/simA")" -parallel-testing-enabled NO "-only-testing:$2" \
        build-for-testing >"$work/$1.log" 2>&1 || {
        grep -m8 -E 'error:|failed' "$work/$1.log" | cut -c1-200
        exit 1
    }
}
snapshot() {
    # Adding the separately signed test bundle changes the signature of
    # the launcher. Normalize only a private copy. Compare app code and the
    # three loaded frameworks byte for byte, including their signatures.
    cp "$app/SecureCom" "$work/$1.launcher"
    /usr/bin/codesign --remove-signature "$work/$1.launcher"
    (cd "$app" && shasum -a 256 SecureCom.debug.dylib Info.plist \
        Frameworks/{SecureMedia.framework/SecureMedia,LiveKitWebRTC.framework/LiveKitWebRTC,RustLiveKitFFI.framework/RustLiveKitFFI}) \
        >"$work/$1.sha256"
}
echo "Preparing UI tests at ${SECONDS}s"
if [[ ! -f "$work/reused.json" ]]; then build_suite SecureComPaired SecureComSmokeTests; fi
bash scripts/node.sh scripts/release-check.mjs app developer "$app" "$work/app.json"
snapshot verified
if [[ ${SC_REUSE_AUDIO_BUILD:-0} == 1 && ! -f "$work/reused.json" ]]; then cache save-ui; fi
echo "Starting fresh enrollment at ${SECONDS}s"
for action in enroll compare; do
    bash scripts/node.sh scripts/test-call-attempt.mjs "$work" developer "$action" >"$work/$action.log" 2>&1 || {
        grep -E '^[AB] comparison stopped (at source line [0-9,]+|outside an assertion)$' "$work/$action.log" || true
        exit 1
    }
    echo "Verified disposable $action"
done
echo "Preparing the test host at ${SECONDS}s"
if [[ -f "$work/reused.json" ]]; then
    cache activate
else
    build_suite SecureComChecks SecureComTests
fi
/usr/bin/codesign --verify --deep --strict "$app"
snapshot hosted
cmp "$work/verified.launcher" "$work/hosted.launcher"
cmp "$work/verified.sha256" "$work/hosted.sha256"
echo "Verified identical application code and protected products in the XCTest host"
if [[ ${SC_REUSE_AUDIO_BUILD:-0} == 1 && ! -f "$work/reused.json" ]]; then cache publish; fi
echo "Starting paired checks at ${SECONDS}s"
bash scripts/node.sh scripts/test-initial-audio.mjs "$work" "$1"
echo "Completed paired checks at ${SECONDS}s"
