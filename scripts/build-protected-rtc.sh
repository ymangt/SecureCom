#!/bin/bash
# Build an audio-only derivative from a dedicated, pinned, synced source tree.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
base="$PWD/SecureMedia/RTC"
work=${1:?pass a private, synced WebRTC work directory}
[[ $work = /* && -d $work/_source/webrtc/src ]] || exit 2
python3.13 -B scripts/verify-protected-source.py "$work"
export HOME="$work/home" DEPOT_TOOLS_DIR="$work/_source/depot_tools" DEPOT_TOOLS_UPDATE=0
export PATH="$DEPOT_TOOLS_DIR:$PATH"
mkdir -p "$HOME"
cd "$work/_source/webrtc/src"
[[ $(git rev-parse HEAD) == 7c1a802ab4e0d74f28ee997678346b3e753ef42a ]]
[[ $(git -C "$DEPOT_TOOLS_DIR" rev-parse HEAD) == f16280dcfa3b87960a46ddd57f019f0f6a66c683 ]]
if git diff --quiet HEAD; then
    git apply "$base/webrtc.patch"
fi
git diff HEAD | cmp - "$base/webrtc.patch"
cmp -s "$base/Fence.hpp" api/sc_protection.h || cp "$base/Fence.hpp" api/sc_protection.h
log=$(mktemp -d "$work/rtc-logs.XXXXXXXX")
echo "$log"
for platform in simulator device; do
    dest=out/secure-$platform
    mkdir -p "$dest"
    cp "$base/$platform.gn" "$dest/args.gn"
    buildtools/mac/gn gen "$dest" > "$log/$platform.gn" 2>&1 || { tail -20 "$log/$platform.gn"; exit 1; }
    third_party/ninja/ninja -j "${SC_BUILD_JOBS:-10}" -C "$dest" ios_framework_bundle >"$log/$platform.log" 2>&1 || {
        grep -m 10 -E 'error:|FAILED|ninja:|Error' "$log/$platform.log" | cut -c1-250
        exit 1
    }
    if [[ $platform == simulator ]]; then sdk=iphonesimulator; else sdk=iphoneos; fi
    result="$work/rtc/$sdk"
    # Never merge a fresh framework into a previous header/resource tree.
    if [[ -e $result ]]; then mv "$result" "$log/previous-$sdk"; fi
    mkdir -p "$result"
    cp -R "$dest/LiveKitWebRTC.framework" "$result/"
    (
        cd "$result"
        binary=LiveKitWebRTC.framework/LiveKitWebRTC
        LC_ALL=C grep -aFq 'scInstallProtection:perform:prepare:transform:ticket:' "$binary"
        LC_ALL=C grep -aFq 'scBindReceiver:ticket:trailer:' "$binary"
        if LC_ALL=C grep -aFq 'scSetAudioFixture:' "$binary"; then exit 1; fi
        find LiveKitWebRTC.framework -type f | LC_ALL=C sort | while read -r filename; do
            shasum -a 256 "$filename"
        done > framework.sha256
        grep 'framework/LiveKitWebRTC$' framework.sha256
    )
done
