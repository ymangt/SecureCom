#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
w="$PWD/build/Phase1B/mandatory"
src="$w/objects"
tls="$PWD/build/PeerTLS/macosx"
(cd "$tls"; shasum -a 256 -c archives.sha256)
sf="$src/sframe-6a37f061f4eda0c6594c91ecf99b5ff498c8c124"
for mode in release address thread; do
    case "$mode" in
        release) flags=(-O2) ;;
        address) flags=(-O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
        thread) flags=(-O1 -g -fsanitize=thread) ;;
    esac
    xcrun clang++ -std=c++20 -DOPENSSL_3 -I"$src" -isystem "$sf/include" -isystem "$tls/public" \
        "${flags[@]}" -fno-omit-frame-pointer -Wall -Wextra -Werror -Wno-unused-parameter \
        ProtectedMediaHarness/Mandatory/GateTests.cpp "$sf"/src/*.cpp "$tls/libcrypto.a" -o "$w/gate-$mode"
    "$w/gate-$mode"
done
