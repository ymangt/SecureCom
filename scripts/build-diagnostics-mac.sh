#!/bin/bash
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
node -e 'const [a,b]=process.versions.node.split(".").map(Number);if(a<24||(a===24&&b<6))process.exit(1)' ||
    { echo 'Install Node 24.6 or later under /opt/homebrew or /usr/local.' >&2; exit 1; }
[[ -d Backend/node_modules/livekit-server-sdk ]] || { echo 'Run npm ci --prefix Backend first.' >&2; exit 1; }
mkdir -p "$root/build"
# Stage out of sight. Only a complete, verified bundle can replace Current.
build=$(mktemp -d "$root/build/.mac.XXXXXXXX")
current="$root/build/Current/SecureCom Diagnostics.app"
mkdir -p "$root/build/Current"
app="$build/SecureCom Diagnostics.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"/{Backend,DiagnosticsCollector,docs,scripts}
swift build -c release --package-path DiagnosticsMac
bin=$(swift build -c release --package-path DiagnosticsMac --show-bin-path)
cp "$bin/SecureComDiagnostics" "$contents/MacOS/"
# A local development bundle runs the same simulator entry point as npm start.
# Only the project location is embedded. Enrollment remains in Backend/private.
printf '%s' "$root/Backend" > "$resources/project-backend.txt"
cp Backend/{server,managed,media,start,evidence,diagnostics}.mjs Backend/package-lock.json "$resources/Backend/"
cp -R Backend/node_modules "$resources/Backend/"
cp DiagnosticsCollector/{collector,controller,launch,private,publish,review}.mjs "$resources/DiagnosticsCollector/"
cp scripts/{diagnostics,report}.mjs "$resources/scripts/"
cp docs/reviewer.md "$resources/docs/"
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>SecureCom Diagnostics</string>
<key>CFBundleExecutable</key><string>SecureComDiagnostics</string>
<key>CFBundleIdentifier</key><string>com.ymangt.SecureComDiagnostics</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Receive reviewed diagnostic events from the selected development phones on your private network.</string>
</dict></plist>
PLIST
plutil -replace CFBundleVersion -string "$(date -u +%Y%m%d%H%M%S)" "$contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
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
    rmdir "$build"
fi
echo "$current"
