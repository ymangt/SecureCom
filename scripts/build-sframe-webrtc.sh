#!/bin/bash
# Large optional source build. No dependency is installed into the app.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
base="$PWD/build/Phase1B/mandatory"
overlay="$PWD/ProtectedMediaHarness/Mandatory/boundaries.py"
output="$base/instrumented"
if [[ ${1:-} == --verify-rebuild ]]; then
    output="$base/rebuilt"
    shift
fi
[[ $# == 0 ]] || exit 2
mkdir -p "$base"
work=$(mktemp -d "$base/rtc-build.XXXXXXXX")
echo "Private WebRTC build and logs under $work"
recipe_id=0d1a5f8344c05bf0cf92efd313edcf3f4caf398c
rtc=7c1a802ab4e0d74f28ee997678346b3e753ef42a
tools=f16280dcfa3b87960a46ddd57f019f0f6a66c683
recipe="$work/webrtc-build-$recipe_id/scripts"
python=$(command -v python3.13)
export HOME="$work/home" GIT_TERMINAL_PROMPT=0 DEPOT_TOOLS_UPDATE=0
export WEBRTC_REPO_URL=https://github.com/livekit/libwebrtc.git
export DEPOT_TOOLS_DIR="$work/_source/depot_tools"
mkdir -p "$HOME" "$DEPOT_TOOLS_DIR"
curl --proto '=https' --proto-redir '=https' --retry 2 -fLsS \
    "https://codeload.github.com/webrtc-sdk/webrtc-build/tar.gz/$recipe_id" -o "$work/recipe.tar.gz"
echo "cbd4793e56f593f051dc272c36cb2f5b1c68f18093d349ae7b8cc648266b0402  $work/recipe.tar.gz" | shasum -a 256 -c -
tar xzf "$work/recipe.tar.gz" -C "$work"
grep -Fxq "WEBRTC_COMMIT=$rtc" "$recipe/../VERSION"
git -C "$DEPOT_TOOLS_DIR" init -q
git -C "$DEPOT_TOOLS_DIR" remote add origin https://chromium.googlesource.com/chromium/tools/depot_tools.git
git -C "$DEPOT_TOOLS_DIR" fetch --depth=1 origin "$tools"
git -C "$DEPOT_TOOLS_DIR" checkout -q --detach "$tools"
"$python" "$recipe/build.py" sync apple_prefixed --no-history --work-dir "$work" >"$work/sync.log" 2>&1
export PATH="$DEPOT_TOOLS_DIR:$PATH"
bash -c 'source "$DEPOT_TOOLS_DIR/bootstrap_python3"; bootstrap_python3'
cd "$work/_source/webrtc/src"
[[ "$(git rev-parse HEAD)" == "$rtc" && "$(git -C "$DEPOT_TOOLS_DIR" rev-parse HEAD)" == "$tools" ]]
git diff --exit-code --quiet HEAD
patch -s -p1 < "$recipe/patches/apple_prefix.patch"
"$python" "$overlay" "$PWD"
git diff HEAD >"$work/fixture.patch"
cp api/sc_fixture.h "$work/"
for platform in simulator device; do
    target="out/fixture-$platform"
    # The pinned LLD does not understand the device SDK's arm64e.x1 stubs.
    # Preserve symbols since its llvm-strip misaligns the Xcode linker output.
    flags=$(PYTHONPATH="$recipe" "$python" -c '
import build,sys
platform = sys.argv[1]
args = build.apple_common_gn_args(False) + dict(build.APPLE_PLATFORMS)["iOS-arm64-"+platform]
args += ["use_remoteexec=false"]
if platform=="device":
    args += ["use_lld=false","enable_stripping=false"]
print(build.gn_args_str(args))' "$platform")
    gn gen "$target" --args="$flags"
    autoninja -C "$target" -j 10 ios_framework_bundle >"$work/$platform.log" 2>&1
    if [[ $platform == simulator ]]; then sdk=iphonesimulator; else sdk=iphoneos; fi
    dest="$output/$sdk"
    mkdir -p "$dest"
    cp -R "$target/LiveKitWebRTC.framework" "$dest/"
    shasum -a 256 "$overlay" "$(dirname "$overlay")/QueueScope.hpp" | cut -d' ' -f1 >"$dest/overlay.sha256"
    (cd "$dest"
     find LiveKitWebRTC.framework -type f | LC_ALL=C sort | while read -r file; do
         shasum -a 256 "$file"
     done >framework.sha256)
    echo "Built isolated $sdk framework"
done
