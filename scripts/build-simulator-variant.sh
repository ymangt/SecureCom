#!/bin/bash
# stdout is the verified application path consumed by Diagnostics.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
[[ $# == 1 && -z "${SC_TEST_FLAGS:-}" ]] || { echo 'Expected one variant and no SC_TEST_FLAGS.' >&2; exit 64; }
config=Release
case "$1" in
  developer) config=Debug; folder=Developer ;;
  instrumented) folder=Instrumented ;;
  standard) folder=Standard ;;
  *) echo 'Expected standard, instrumented or developer.' >&2; exit 64 ;;
esac
/usr/bin/python3 -B scripts/protected-app.py check >&2
dd="$PWD/build/SimulatorBuild"
products="$dd/$folder"
mkdir -p "$products"
# The app graph is local. Only the separate protected SDK host resolves sources.
args=(-project SecureCom.xcodeproj -scheme SecureCom -derivedDataPath "$products")
sc_xcodebuild "${args[@]}" -configuration "$config" \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -disableAutomaticPackageResolution -skipPackageUpdates ARCHS="$(uname -m)" ONLY_ACTIVE_ARCH=YES \
  "SC_VARIANT=$1" build > "$dd/$1.log" 2>&1 || { tail -30 "$dd/$1.log" >&2; exit 1; }
app="$products/Build/Products/$config-iphonesimulator/SecureCom.app"
bash scripts/node.sh scripts/release-check.mjs app "$1" "$app" "$products/manifest.json"
printf '%s\n' "$app"
