#!/bin/bash
# Test dependency, macOS only. Never install a system library or link this into the app.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
root="$PWD/build/PeerTLS"
mkdir -p "$root"
cd "$root"
revision=9ad24e37bd811266de61a78e96e79b115c74ce1a
fetch() {
    if [[ ! -s "$2" ]]; then
        curl --proto '=https' --proto-redir '=https' --retry 2 -fLsS "$1" -o "$2.partial"
        mv "$2.partial" "$2"
    fi
    printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
}
fetch "https://codeload.github.com/google/boringssl/tar.gz/$revision" boringssl.tar.gz \
    44914459f47229ecf93bf385f4cdd526d4ff12853e6f57abab56f3812d36c81b
fetch https://www.rfc-editor.org/rfc/rfc9881.txt rfc9881.txt \
    20ae3b519bc69e32989fa6e625ab8746453eddf457e20ddbfd79d841a44237a2
cmake=cmake
if ! command -v cmake >/dev/null; then
    # Pinned universal2 wheel only. Install into this ignored build tree.
    wheel=cmake-3.31.6-py3-none-macosx_10_10_universal2.whl
    if [[ ! -f "$wheel" ]]; then
        python3 -m pip download --no-deps --only-binary=:all: --no-cache-dir --dest . cmake==3.31.6
    fi
    echo "da9d4fd9abd571fd016ddb27da0428b10277010b23bb21e3678f8b9e96e1686e  $wheel" | shasum -a 256 -c -
    tools=$(mktemp -d "$root/cmake.XXXXXX")
    python3 -m pip install --no-cache-dir --no-index --no-deps --target "$tools" "$wheel"
    cmake="$tools/cmake/data/bin/cmake"
fi
work=$(mktemp -d "$root/boring.XXXXXX")
tar -xzf boringssl.tar.gz -C "$work"
src="$work/boringssl-$revision"
"$cmake" -S "$src" -B "$work/lib" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF -DCMAKE_OSX_ARCHITECTURES=arm64
"$cmake" --build "$work/lib" --target ssl crypto -j "${SC_BUILD_JOBS:-8}"
ln -sfn "$src" "$root/reference-source"
ln -sfn "$work/lib" "$root/reference-lib"
shasum -a 256 reference-lib/libssl.a reference-lib/libcrypto.a > reference.sha256
