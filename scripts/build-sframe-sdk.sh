#!/bin/bash
# Isolate the modified Swift module, headers and all products from app builds.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
w="$PWD/build/Phase1B/mandatory"
packages="$PWD/build/PeerTLS/DD/SourcePackages"
mkdir -p "$w"
bash scripts/node.sh scripts/release-check.mjs dependencies "$packages"
python3 ProtectedMediaHarness/Mandatory/prepare_sdk.py
case ${1:-iphonesimulator} in
    iphoneos) destination='generic/platform=iOS' ;;
    iphonesimulator) destination='generic/platform=iOS Simulator' ;;
    *) exit 2 ;;
esac
xcodebuild -project "$w/work/Vendor/ProtectedSDK/ProtectedSDK.xcodeproj" -scheme ProtectedSDK -configuration Release \
    -destination "$destination" -clonedSourcePackagesDirPath "$packages" -derivedDataPath "$w/DD" \
    -disableAutomaticPackageResolution -skipPackageUpdates ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build \
    >"$w/sdk-${1:-iphonesimulator}.log" 2>&1
bash scripts/node.sh scripts/release-check.mjs dependencies "$packages"
