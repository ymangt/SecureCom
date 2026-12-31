#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$1
src="$work/crypto"
tls="$work/tls/macosx"
(cd "$tls"; shasum -a 256 -c archives.sha256)
(cd "$src/macosx"; shasum -a 256 -c compiled.sha256)
dest=$(mktemp -d "$work/gates.XXXXXXXX")
echo "$dest"
shasum -a 256 "$0" ProtectedMediaHarness/Integrated/Gate{Fixture.hpp,Tests.cpp} \
    ProtectedMediaHarness/ProtectedShutdown.cpp SecureMedia/Native/Gate.hpp SecureMedia/RTC/Fence.hpp \
    "$src"/src/*.{cpp,h} "$src"/include/sframe/*.h "$src/namespace.h" \
    "$src/macosx/libsframe.a" "$tls/libcrypto.a" >"$dest/inputs.sha256"
for mode in release address thread; do
    inputs=(-DOPENSSL_3 -Wno-unused-parameter -fno-omit-frame-pointer "$src"/src/*.cpp)
    case $mode in
        release) flags=(-O2 -DSC_EXHAUST=1); inputs=("$src/macosx/libsframe.a") ;;
        address) flags=(-O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all) ;;
        thread) flags=(-O1 -g -fsanitize=thread) ;;
    esac
    for test in ProtectedMediaHarness/Integrated/GateTests.cpp ProtectedMediaHarness/ProtectedShutdown.cpp; do
        binary="$dest/$mode-$(basename "$test" .cpp)"
        echo "Testing $mode $test"
        xcrun clang++ -std=c++20 -Wall -Wextra -Werror -I"$src" -isystem "$src/include" -isystem "$tls/public" \
            "${flags[@]}" "$test" "${inputs[@]}" "$tls/libcrypto.a" -o "$binary"
        shasum -a 256 "$binary" >>"$dest/inputs.sha256"
        python3.13 -c 'import subprocess,sys; sys.exit(subprocess.run([sys.argv[1]], timeout=180).returncode)' "$binary"
    done
done
shasum -a 256 -c "$dest/inputs.sha256" >/dev/null
