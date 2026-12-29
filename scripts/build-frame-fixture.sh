#!/bin/bash
# Private, test-only inputs. Requires build-peer-tls.sh and CMake 3.22+.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
source scripts/build-workers.sh
root="$PWD/build/Phase1B"
tls="$PWD/build/PeerTLS"
mkdir -p "$root"
cmake=$(command -v cmake || find "$tls" -path '*/cmake/data/bin/cmake' -type f -print -quit)
test -x "$cmake" || { echo 'CMake missing. Run build-peer-reference.sh first.' >&2; exit 1; }
cd "$root"
fetch() {
    if [[ ! -s "$2" ]]; then
        curl --proto '=https' --proto-redir '=https' --retry 2 -fLsS "$1" -o "$2.partial"
        mv "$2.partial" "$2"
    fi
    echo "$3  $2" | shasum -a 256 -c -
}
rev=6a37f061f4eda0c6594c91ecf99b5ff498c8c124
fetch "https://codeload.github.com/cisco/sframe/tar.gz/$rev" cisco.tar.gz \
    91528ae4a8dbb2c39915b5335d8d382d4daa8e41961da20341955992090dc388
fetch https://downloads.xiph.org/releases/opus/opus-1.6.1.tar.gz opus-1.6.1.tar.gz \
    6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1
fetch https://www.rfc-editor.org/rfc/rfc9605.txt rfc9605.txt \
    444ae64da1eef6e9467b1639d3e731620f7058d4aa8068dd60db7f37456979c2
work=$(mktemp -d "$root/deps.XXXXXX")
tar xzf cisco.tar.gz -C "$work"
tar xzf opus-1.6.1.tar.gz -C "$work"
sf="$work/sframe-$rev"
opus="$work/opus-1.6.1"
if (( $# == 0 )); then set -- macosx iphonesimulator iphoneos; fi
for sdk in "$@"; do
    case "$sdk" in
        macosx) platform=() ;;
        iphonesimulator|iphoneos) platform=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY) ;;
        *) exit 2 ;;
    esac
    (cd "$tls/$sdk" && shasum -a 256 -c archives.sha256)
    out="$work/$sdk"
    mkdir -p "$out/include"
    cp "$sf"/LICENSE* "$out/SFrame-LICENSE"
    cp "$opus/COPYING" "$out/Opus-COPYING"
    sed 's/@SFRAME_CXX_NAMESPACE@/sframe/g' "$sf/cmake/namespace.h.in" > "$out/include/namespace.h"
    args=(-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$sdk" --show-sdk-path)")
    "$cmake" -S "$opus" -B "$out/opus" "${args[@]}" ${platform[@]+"${platform[@]}"} \
        -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_DISABLE_INTRINSICS=ON
    "$cmake" --build "$out/opus" --target opus -j "${SC_BUILD_JOBS:-8}"
    cp "$out/opus/libopus.a" "$out/"
    cp "$opus"/include/*.h "$out/include/"
    cp -R "$sf"/include/* "$out/include/"
    case "$sdk" in
        macosx) target="arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version)" ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
    esac
    (
        cd "$out"
        xcrun --sdk "$sdk" clang++ -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" \
            -DOPENSSL_3 -std=c++17 -O2 -Iinclude -I"$tls/$sdk/public" -c "$sf"/src/*.cpp
        xcrun ar rcs libsframe.a ./*.o
        shasum -a 256 libopus.a libsframe.a > libraries.sha256
    )
    ln -sfn "$out" "$root/$sdk"
    echo "Built $sdk"
done
