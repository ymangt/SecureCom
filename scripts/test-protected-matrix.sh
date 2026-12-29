#!/bin/bash
# Run one deterministic group against an explicitly chosen, disposable simulator.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 3 || $# == 5 ]] || { echo "Usage: $0 private-root simulator-uuid group [initiator first-approval]" >&2; exit 2; }
work=$1
device=$2
group=$3
[[ $work = /* && -d $work && $device =~ ^[a-fA-F0-9-]{36}$ ]] || exit 2
unset SC_PACKAGE SC_EXTERNAL SC_AUDIT SC_ABRUPT SC_SDK_PROBES SC_TRACE SC_STOP_CHECKS
export SC_TEST_SUITE=0002
server=Backend/private/bin/livekit-server
client="$work/protected-client"
case $group in
    direct) ;;
    package) export SC_PACKAGE=1; client="$work/shipment/consumer-iphonesimulator" ;;
    sdk) export SC_SDK_PROBES=1; client="$work/sdk-probe-client" ;;
    observed) export SC_AUDIT=1; client="$work/observed-client"
              server=build/Phase1B/mandatory/receipt-server ;;
    external) export SC_PACKAGE=1 SC_EXTERNAL=1; client="$work/shipment/consumer-iphonesimulator"
              server="$work/receipts/receipt-server" ;;
    *) echo "Choose direct, package, sdk, observed or external." >&2; exit 2 ;;
esac
roles=(11 12 21 22)
if [[ $# == 5 ]]; then
    [[ $4 = [12] && $5 = [12] ]] || exit 2
    roles=("$4$5")
fi
driver=ProtectedMediaHarness/Integrated
python3.13 -B scripts/verify-protected-release.py "$work"
python3.13 -B scripts/verify-protected-release.py --audio-only "$client" "$work/protected-client"
dest=$(mktemp -d "$work/$group.XXXXXXXX")
echo "Private evidence in $dest"
inventory() {
    shasum -a 256 Vendor/ProtectedMedia.json "$client" "$work/protected-client" "$server" \
        "$work/shipment/contents.sha256" "$work/rtc/iphonesimulator/LiveKitWebRTC.framework/LiveKitWebRTC" \
        "$driver"/* ProtectedMediaHarness/Mandatory/{markers,receipts}.mjs ProtectedMediaHarness/Mandatory/relay.py \
        scripts/{node.sh,test-protected-matrix.sh,test-protected-packets.sh,verify-protected-abi.py,verify-protected-release.py,build-protected-probes.sh,build-observed-client.sh,build-frame-receipts.sh} \
        scripts/peer-approval-fixture.swift scripts/{synthetic-audio,peer-tls-interop,peer-tls-json,peer-tls-service,peer-tls-profile,peer-tls-relay}.mjs \
        Backend/{media.mjs,package-lock.json}
}
inventory >"$dest/inputs.sha256"
for pair in "${roles[@]}"; do
    log="$dest/$pair.log"
    SC_INITIATOR=${pair:0:1} SC_FIRST=${pair:1:1} bash scripts/node.sh "$driver/rooms.mjs" "$work" "$device" all >"$log" 2>&1 || {
        tail -15 "$log" >&2
        exit 1
    }
    grep '^trials ' "$log"
done
inventory | cmp - "$dest/inputs.sha256"
(cd "$dest" && shasum -a 256 inputs.sha256 ./*.log > results.sha256)
