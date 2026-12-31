#!/bin/bash
# Check conformance and retirement on the same native libraries used on each platform.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
[[ $# == 1 || $# == 2 ]] || { echo "Expected private root and optional simulator UUID" >&2; exit 2; }
work=$1
id=${2:-}
[[ $work = /* && -d $work && ( -z $id || $id =~ ^[a-fA-F0-9-]{36}$ ) ]] || exit 2
dest=$(mktemp -d "$work/vectors.XXXXXXXX")
echo "$dest"
src="$work/crypto"
vectors="$src/test/test-vectors.json"
test=ProtectedMediaHarness/ProtectedVectors.cpp
shutdown=ProtectedMediaHarness/ProtectedShutdown.cpp
python3.13 -B - "$vectors" >"$dest/SFrameAnswers.h" <<'PY'
from hashlib import sha256
from pathlib import Path
import json,sys
data=Path(sys.argv[1]).read_bytes()
if sha256(data).hexdigest()!="533deb45e206af81a4fbc63d82e4ff1a07bff0e04cdd12384d2b5ab91a4b2ad8":
    raise SystemExit("Unexpected Cisco vector file")
v=json.loads(data)
example,=[s for s in v["sframe"] if s["cipher_suite"]==5]
if (len(v["header"])!=289 or example["kid"]!=0x123 or example["ctr"]!=0x4567 or
    example["ct"]!="990123456794f509d36e9beacb0e261d99c7d1e972f1fed787d4049f17ca21353c1cc24d56ceabced279"):
    raise SystemExit("Expected RFC 9605 Appendix C.3 example")
print("constexpr Example headers[]={")
for h in v["header"]:
    raw=bytes.fromhex(h["encoded"])
    print("{%dULL,%dULL,%d,{%s}},"%(h["kid"],h["ctr"],len(raw),",".join(map(str,raw))))
print("};")
print("constexpr uint64_t kid=%d,counter=%d;"%(example["kid"],example["ctr"]))
for name in ("base_key","pt","metadata","ct"):
    raw=bytes.fromhex(example[name])
    print("constexpr std::array<uint8_t,%d> %s={%s};"%(len(raw),name,",".join(map(str,raw))))
PY
shasum -a 256 "$vectors" "$dest/SFrameAnswers.h" "$test" "$shutdown" "$0" \
    ProtectedMediaHarness/Integrated/GateFixture.hpp SecureMedia/Native/Gate.hpp SecureMedia/RTC/Fence.hpp \
    >"$dest/inputs.sha256"
for sdk in macosx iphoneos iphonesimulator; do
    case $sdk in
        macosx) target=arm64-apple-macos$(xcrun --sdk macosx --show-sdk-version) ;;
        iphoneos) target=arm64-apple-ios27.0 ;;
        iphonesimulator) target=arm64-apple-ios27.0-simulator ;;
    esac
    tls="$work/tls/$sdk"
    lib="$src/$sdk"
    (cd "$tls"; shasum -a 256 -c archives.sha256)
    (cd "$lib"; shasum -a 256 -c compiled.sha256)
    shasum -a 256 "$lib/libsframe.a" "$tls/libcrypto.a" >>"$dest/inputs.sha256"
    for source in "$test" "$shutdown"; do
        output="$dest/$sdk"
        if [[ $source == "$shutdown" ]]; then output="$dest/shutdown-$sdk"; fi
        xcrun --sdk "$sdk" clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
            -std=c++20 -O2 -Wall -Wextra -Werror -I"$dest" -I"$src" -I"$src/src" \
            -isystem "$src/include" -isystem "$tls/public" "$source" \
            "$lib/libsframe.a" "$tls/libcrypto.a" -o "$output"
        shasum -a 256 "$output" >>"$dest/inputs.sha256"
        echo "Linked $sdk $source"
        if [[ $sdk == macosx ]]; then "$output"; fi
        if [[ $sdk == iphonesimulator && -n $id ]]; then xcrun simctl spawn "$id" "$output"; fi
    done
done
shasum -a 256 -c "$dest/inputs.sha256" >/dev/null
