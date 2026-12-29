#!/bin/bash
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
source scripts/build-workers.sh
bash scripts/node.sh --version >/dev/null
export PATH="$root/build/Toolchain/node-$(cat .node-version)/bin:$PATH"
[[ -d Backend/node_modules/livekit-server-sdk ]] || { echo 'Run bash scripts/node.sh npm ci --prefix Backend first.' >&2; exit 1; }
[[ $# == 0 || ( $# == 1 && ${1:-} == --stage-only ) ]] || { echo "Usage: $0 [--stage-only]" >&2; exit 2; }
mkdir -p "$root/build"
# Stage out of sight. Only a complete, verified bundle can replace Current.
build=$(mktemp -d "$root/build/.mac.XXXXXXXX")
current="$root/build/Current/SecureCom Diagnostics.app"
app="$build/SecureCom Diagnostics.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"/{Backend,DiagnosticsCollector,docs,scripts}
builder=(swift build -c release --package-path DiagnosticsMac)
if [[ -n ${SC_BUILD_JOBS:-} ]]; then builder+=(-j "$SC_BUILD_JOBS"); fi
if [[ ${1:-} == --stage-only ]]; then builder+=(--scratch-path "$build/swift"); fi
"${builder[@]}"
bin=$("${builder[@]}" --show-bin-path)
cp "$bin/SecureComDiagnostics" "$contents/MacOS/"
# A local development bundle runs the same simulator entry point as npm start.
# Only the project location is embedded. Enrollment remains in Backend/private.
printf '%s' "$root/Backend" > "$resources/project-backend.txt"
cp Backend/{server,managed,media,start,evidence,diagnostics,phone-policy,approval-v3,call-relay}.mjs Backend/package{,-lock}.json "$resources/Backend/"
# Install the locked production tree in staging. Never copy local extras.
node_path=$(node -p 'process.execPath')
printf '%s' "$node_path" > "$resources/node-path.txt"
npm ci --prefix "$resources/Backend" --omit=dev --ignore-scripts --no-audit --no-fund --prefer-offline
cp DiagnosticsCollector/{collector,controller,launch,performance,private,publish,review}.mjs "$resources/DiagnosticsCollector/"
# AXe is an optional local dependency. Pin its executable, never bundle a third-party binary.
observer="${SC_AXE_BIN:-$(command -v axe || true)}"
if [[ -n "$observer" && -x "$observer" ]]; then
    node --input-type=module -e 'import fs from "node:fs";import {digest} from "./DiagnosticsCollector/private.mjs";
      const path=fs.realpathSync(process.argv[1]);console.log(JSON.stringify({path,sha:digest(fs.readFileSync(path))}))' "$observer" > "$resources/observer.json"
else
    printf '%s\n' '{"disabled":true}' > "$resources/observer.json"
fi
cp scripts/{diagnostics,performance,report}.mjs "$resources/scripts/"
cp docs/reviewer.md "$resources/docs/"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>SecureCom Diagnostics</string>
<key>CFBundleExecutable</key><string>SecureComDiagnostics</string>
<key>CFBundleIdentifier</key><string>com.ymangt.SecureComDiagnostics</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Receive reviewed diagnostic events from the selected development phones on your private network.</string>
</dict></plist>
PLIST
plutil -replace CFBundleVersion -string "$(date -u +%Y%m%d%H%M%S)" "$contents/Info.plist"
codesign --force --sign - "$app"
node scripts/release-check.mjs mac "$app" "$build/manifest.json"
if [[ ${1:-} == --stage-only ]]; then
    printf '\n%s\n' "$app"
    exit 0
fi
mkdir -p "$root/build/Current"
# Same filesystem, so the path never goes missing during an update. Keep the
# replaced development bundle out of Finder and Launch Services discovery.
if [[ -e "$current" || -L "$current" ]]; then
    [[ ! -L "$current" && "$(plutil -extract CFBundleIdentifier raw "$current/Contents/Info.plist")" == com.ymangt.SecureComDiagnostics ]] ||
        { echo 'Unexpected app at Diagnostics destination.' >&2; exit 1; }
    swift -e 'import Darwin
        let args = CommandLine.arguments
        guard renamex_np(args[1], args[2], UInt32(RENAME_SWAP)) == 0 else {
            perror("Could not update Diagnostics")
            exit(1)
        }' "$app" "$current"
    mv "$app" "$build/previous.bundle"
else
    mv "$app" "$current"
fi
mv "$build/manifest.json" "$root/build/Current/manifest.json"
if [[ ! -e "$build/previous.bundle" ]]; then rmdir "$build"; fi
echo "$current"
