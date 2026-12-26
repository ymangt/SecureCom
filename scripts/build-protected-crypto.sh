#!/bin/bash
# Build the pinned Cisco/OpenSSL implementation separately from the experiments.
set -euo pipefail
umask 077
export ZERO_AR_DATE=1
cd "$(dirname "$0")/.."
root=$PWD
work=${1:?private output directory}
[[ $work = /* ]] || exit 2
mkdir -p "$work"
archive="$root/build/Phase1B/cisco.tar.gz"
echo "91528ae4a8dbb2c39915b5335d8d382d4daa8e41961da20341955992090dc388  $archive" | shasum -a 256 -c -
src=$(mktemp -d "$work/cisco.XXXXXXXX")
tar xzf "$archive" -C "$src" --strip-components=1
(cd "$src"; patch -F0 -s -p1 < "$root/SecureMedia/Native/cisco.patch")
sed 's/@SFRAME_CXX_NAMESPACE@/sc_sframe/g' "$src/cmake/namespace.h.in" >"$src/namespace.h"
for sdk in macosx iphonesimulator iphoneos; do
    case $sdk in
        macosx) target=arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version) ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
    esac
    tls="$work/tls/$sdk"
    (cd "$tls"; shasum -a 256 -c archives.sha256)
    flags=(-target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" -O2
           -fvisibility=hidden -ffile-prefix-map="$src"=. -ffile-prefix-map="$root"=. -I"$src" -isystem "$src/include" -isystem "$tls/public")
    mkdir "$src/$sdk"
    (
        cd "$src/$sdk"
        xcrun clang++ "${flags[@]}" -DOPENSSL_3 -std=c++20 -c "$src"/src/*.cpp
        xcrun ar rcs libsframe.a ./*.o
        xcrun clang "${flags[@]}" -std=c11 -Wall -Wextra -Werror -c "$root/SecureMedia/TLS/PeerTLS.c" -o PeerTLS.o
        shasum -a 256 libsframe.a PeerTLS.o > compiled.sha256
    )
done
ln -sfn "$src" "$work/crypto"
