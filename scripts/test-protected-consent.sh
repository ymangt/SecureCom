#!/bin/bash
# Exercise CallConsent from the actual extracted simulator framework.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 3 ]] || { echo "Usage: $0 private-root simulator-uuid archive.zip" >&2; exit 2; }
work=$1
id=$2
zip=$3
[[ $work = /* && -f $zip && $id =~ ^[a-fA-F0-9-]{36}$ ]] || exit 2
dest=$(mktemp -d "$work/consent.XXXXXXXX")
echo "$dest"
python3.13 -B scripts/verify-protected-release.py "$work"
# Compare every entry with the approved build before extracting any file.
python3.13 -B - "$work/shipment" "$zip" "$dest" <<'PY'
from pathlib import Path
import runpy,sys
package,archive,dest=map(Path,sys.argv[1:])
verify = runpy.run_path("scripts/archive-protected-call.py")["verify_archive"]
verify(archive, package/"Distribution", dest)
PY
flags=()
for name in SecureMedia LiveKitWebRTC RustLiveKitFFI; do
    slice=ios-arm64-simulator
    if [[ $name == RustLiveKitFFI ]]; then slice=ios-arm64_x86_64-simulator; fi
    flags+=(-Xlinker -rpath -Xlinker "@executable_path/Distribution/$name.xcframework/$slice")
done
for profile in 0002 0001; do
    signer=(-module-name "ConsentFixture$profile")
    if [[ $profile == 0001 ]]; then signer+=(-DSC_M1_FIXTURE); fi
    xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios27.0-simulator \
        -swift-version 6 -warnings-as-errors -parse-as-library -O -whole-module-optimization \
        -module-cache-path "$dest/cache" -F "$dest/Distribution/SecureMedia.xcframework/ios-arm64-simulator" \
        -framework SecureMedia "${flags[@]}" "${signer[@]}" SecureMedia/Approval/*.swift \
        ProtectedMediaHarness/ConsentTests.swift -o "$dest/check-$profile"
    xcrun simctl spawn "$id" "$dest/check-$profile"
done
# Link the real pairing, wire and approval code with the public package only.
# No private package sources, call controller, room SDK or fixture signer.
client=(SecureCom/{CallDeployment,CallState,DeploymentPolicy,DeviceIdentity,VerifiedPeerStore,PeerVerification,ApprovalAuthorization,ServiceJSON,ServiceCodec,ServiceView,ServiceRecords,ServiceTransport}.swift)
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios27.0-simulator \
    -swift-version 6 -default-isolation MainActor -warnings-as-errors -parse-as-library -O -whole-module-optimization \
    -module-cache-path "$dest/cache" -F "$dest/Distribution/SecureMedia.xcframework/ios-arm64-simulator" \
    -framework SecureMedia "${flags[@]}" "${client[@]}" \
    ProtectedMediaHarness/ApprovalConsumer.swift -o "$dest/check-approval"
otool -L "$dest/check-approval" > "$dest/links.txt"
grep -Fq '@rpath/SecureMedia.framework/SecureMedia' "$dest/links.txt"
if grep -Eq 'LiveKit|CProtectedMedia' "$dest/links.txt"; then exit 1; fi
bash scripts/node.sh scripts/test-protected-approval.mjs "$id" "$dest/check-approval"
bash scripts/node.sh scripts/test-protected-approval.mjs "$id" "$dest/check-approval" --service
shasum -a 256 "$zip" "$dest"/check-* ProtectedMediaHarness/ConsentTests.swift \
    "${client[@]}" ProtectedMediaHarness/ApprovalConsumer.swift \
    scripts/{test-protected-approval,service-approval-fixture}.mjs Backend/{server,approval-v3,call-relay,diagnostics,evidence,phone-policy}.mjs \
    SecureMedia/Approval/*.swift scripts/{archive-protected-call.py,test-protected-consent.sh} >"$dest/inputs.sha256"
