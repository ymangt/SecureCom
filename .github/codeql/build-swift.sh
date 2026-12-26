#!/bin/bash
# Compile the real Swift sources at their repository paths. Run in a clean checkout.
set -euo pipefail
cd "$(dirname "$0")/../.."
case ${1:-} in
    release|debug) configuration=$1 ;;
    *) echo "Usage: $0 release|debug" >&2; exit 2 ;;
esac
for file in Package.swift Package.resolved; do
    if [[ -e "$file" || -L "$file" ]]; then
        echo "Refusing to replace an existing $file" >&2
        exit 1
    fi
done
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/securecom-codeql.XXXXXXXX")
trap 'rm -f Package.swift Package.resolved; rm -rf "$work"' EXIT
cp .github/codeql/Package.swift.in Package.swift
cp SecureCom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved Package.resolved
export SC_CODEQL_LIVEKIT="$work/client-sdk-swift"
cp -R Vendor/client-sdk-swift "$SC_CODEQL_LIVEKIT"

build_module() {
    xcrun swift build --build-system swiftbuild --scratch-path "$work/build" \
        --force-resolved-versions --triple arm64-apple-ios26.0 \
        --sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -c "$configuration" --target "$1"
}

build_module SecureCom
if [[ "$configuration" == debug ]]; then exit 0; fi

# SecureMedia needs the protected LiveKit Swift API. Keep the app's verified
# binary dependency pins for header imports. Never link or run this build.
patch -s -F0 -p1 -d "$SC_CODEQL_LIVEKIT" < SecureMedia/RTC/livekit.patch
cp Vendor/client-sdk-swift/Package.swift "$SC_CODEQL_LIVEKIT/Package.swift"
build_module SecureMedia
