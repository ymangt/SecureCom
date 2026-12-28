#!/bin/bash
# Only run on a fresh, disposable simulator. This target retains the pre-v3
# call model and stock SDK for regression tests, never as a runtime option.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 2 && $1 = /* && $2 =~ ^[0-9A-Fa-f-]{36}$ ]] || { echo "Expected private root and disposable simulator ID" >&2; exit 2; }
dir=$(mktemp -d "$1/stock-history.XXXXXXXX")
echo "$dir"
rev=4f35fa2ce25390c080380588075a906e36253f0f
# BSD tar may stop at the end marker while Git is still writing padding.
# Finish the archive before extraction so pipefail cannot report a false SIGPIPE.
git archive --output="$dir/source.tar" "$rev" -- SecureCom.xcodeproj SecureCom SecureCom-Info.plist SecureCom-Simulator-Info.plist \
  SecureComTests SecureComSmokeTests SecureMedia PeerTLSInteropTests FrameInteropTests Vendor/client-sdk-swift
tar -xf "$dir/source.tar" -C "$dir"
rm "$dir/source.tar"
# Only the optimized-test guards added after the pinned revision. The new
# diagnostic schema, setup and alias assertions run against the current app.
patch -s -p1 -F0 -d "$dir" < scripts/stock-0.4-tests.patch
# Isolate even the historical test host from the current installation.
sed -i '' 's/com\.ymangt\.SecureCom/com.ymangt.SecureComHistory/g' "$dir/SecureCom.xcodeproj/project.xcproj"
for variant in developer standard instrumented; do
    config=Release
    if [[ $variant == developer ]]; then config=Debug; fi
    log="$dir/$variant.log"
    xcodebuild -project "$dir/SecureCom.xcodeproj" -scheme SecureComChecks \
        -derivedDataPath "$dir/DD" -configuration "$config" "SC_VARIANT=$variant" ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES \
        -clonedSourcePackagesDirPath "$1/SourcePackages" -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
        -destination "id=$2" -parallel-testing-enabled NO -only-testing:SecureComTests test >"$log" 2>&1 || {
            grep -m 8 -E 'error:|failed' "$log" | cut -c1-220
            exit 1
        }
    echo "$variant"
    grep 'Executed .* tests, with .*0 failures' "$log" | tail -1
done
