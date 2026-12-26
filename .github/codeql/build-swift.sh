#!/bin/bash
# Compile the checked-in iOS Swift sources. Only the dependency stage runs outside CodeQL.
set -euo pipefail
cd "$(dirname "$0")/../.."
case ${1:-} in
    release|debug) configuration=$1 ;;
    *) echo "Usage: $0 release|debug [dependencies|sources]" >&2; exit 2 ;;
esac
stage=${2:-all}
for file in Package.swift Package.resolved; do
    if [[ -e "$file" || -L "$file" ]]; then
        echo "Refusing to replace an existing $file" >&2
        exit 1
    fi
done
# The two CI steps share only this job's runner temp directory. Local builds
# run both steps with a fresh scratch directory and clean it up on exit.
case "$stage" in
    all) work=$(mktemp -d "${TMPDIR:-/tmp}/securecom-codeql.XXXXXXXX") ;;
    dependencies|sources)
        work="${RUNNER_TEMP:?}/securecom-codeql-$configuration"
        if [[ "$stage" == dependencies ]]; then
            mkdir "$work"
        elif [[ ! -f "$work/ready" ]]; then
            echo "Missing SDK build for $configuration" >&2
            exit 1
        fi ;;
    *) echo "Unknown Swift analysis stage" >&2; exit 2 ;;
esac
cleanup() {
    rm -f Package.swift Package.resolved
    if [[ "$stage" == all ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
cp -p .github/codeql/Package.swift.in Package.swift
cp -p SecureCom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved Package.resolved

build_module() {
    local sdk="$work/$1" target="$2"
    export SC_CODEQL_LIVEKIT="$sdk/client-sdk-swift"
    echo "Building $target ($1 SDK, $configuration)"
    xcrun swift build --build-system swiftbuild --scratch-path "$sdk/build" \
        --force-resolved-versions --triple arm64-apple-ios26.0 \
        --sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -c "$configuration" --target "$target"
}

if [[ "$stage" != sources ]]; then
    mkdir "$work/stock"
    cp -R Vendor/client-sdk-swift "$work/stock/"
    build_module stock LiveKit
    if [[ "$configuration" == release ]]; then
        # SecureMedia needs the protected SDK API. Use the verified binary
        # dependency pins for header imports only, without linking or running.
        mkdir "$work/protected"
        sdk="$work/protected/client-sdk-swift"
        cp -R Vendor/client-sdk-swift "$sdk"
        patch -s -F0 -p1 -d "$sdk" < SecureMedia/RTC/livekit.patch
        cp Vendor/client-sdk-swift/Package.swift "$sdk/Package.swift"
        build_module protected LiveKit
    fi
    touch "$work/ready"
fi
if [[ "$stage" != dependencies ]]; then
    build_module stock SecureCom
    if [[ "$configuration" == release ]]; then
        build_module protected SecureMedia
    fi
fi
