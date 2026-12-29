#!/bin/bash
# No launch switch or fixture identity is compiled into the actual app.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
[[ $# == 2 && $1 = /* && $2 =~ ^[a-fA-F0-9-]{36}$ ]] || { echo 'Expected private root and simulator UUID' >&2; exit 2; }
dest=$(mktemp -d "$1/peer-ui.XXXXXXXX")
echo "$dest"
mkdir -p "$dest"/{SecureComTests,SecureComSmokeTests,PeerTLSInteropTests,FrameInteropTests,SecureMedia/Approval,Vendor}
cp -R SecureCom.xcodeproj SecureCom SecureCom-Info.plist SecureCom-Simulator-Info.plist "$dest/"
/usr/bin/python3 -B scripts/protected-app.py check
cp -cR Vendor/ProtectedApp "$dest/Vendor/"
cp scripts/peer-verification-host.swift "$dest/SecureCom/SecureComApp.swift"
cp scripts/peer-verification-ui.swift "$dest/SecureComSmokeTests/PeerVerificationUITests.swift"
sed -i '' 's/com\.ymangt\.SecureCom/com.ymangt.PairingFixture/g' "$dest/SecureCom.xcodeproj/project.xcproj"
for config in Debug Release; do
    log="$dest/$config.log"
    sc_xcodebuild -project "$dest/SecureCom.xcodeproj" -scheme SecureComChecks -configuration "$config" \
        -destination "id=$2" -derivedDataPath "$dest/dd" \
        -disableAutomaticPackageResolution -skipPackageUpdates -parallel-testing-enabled NO \
        -only-testing:SecureComSmokeTests/PeerVerificationUITests test >"$log" 2>&1 || {
        grep -m8 -E 'error:|failed' "$log" |cut -c1-240
        exit 1
    }
    grep -E 'Synthetic comparison completed|Executed 3 tests, with 0 failures' "$log"
    grep -q 'Executed 3 tests, with 0 failures' "$log"
done
