#!/bin/bash
# Link the release WebRTC RTP codec and the product gate in an isolated
# simulator program. Use Chromium C++ only within the codec translation unit.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
work=$1
id=$2
[[ $work = /* && $id =~ ^[a-fA-F0-9-]{36}$ ]] || exit 2
driver="$PWD/ProtectedMediaHarness/Integrated"
rtc="$work/_source/webrtc/src"
out="$rtc/out/secure-simulator"
src="$work/crypto"
tls="$work/tls/iphonesimulator"
dest=$(mktemp -d "$work/packet.XXXXXXXX")
echo "$dest"
python3.13 -B scripts/verify-protected-source.py "$work" --applied
(cd "$tls"; shasum -a 256 -c archives.sha256)
(cd "$src/iphonesimulator"; shasum -a 256 -c compiled.sha256)
cd "$out"
python3.13 -B - "$driver" "$dest" <<'PY'
from pathlib import Path
from subprocess import check_call, check_output
import shlex, sys
driver,dest=map(Path,sys.argv[1:])
obj='obj/modules/rtp_rtcp/rtp_rtcp_format/rtp_packet.o'
line=check_output(['../../third_party/ninja/ninja','-t','commands',obj],text=True).splitlines()[-1]
args=shlex.split(line)
if args[0]!='../../third_party/llvm-build/Release+Asserts/bin/clang++' or args[-4:]!=['-c','../../modules/rtp_rtcp/source/rtp_packet.cc','-o',obj]:
    raise SystemExit("Unexpected WebRTC RTP compilation")
args[args.index('-MF')+1]=str(dest/'codec.d')
args[-3]=str(driver/'PacketRTC.cc')
args[-1]=str(dest/'codec.o')
check_call(args)
PY
xcrun clang++ -target arm64-apple-ios27.0-simulator -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    --ld-path="$rtc/third_party/llvm-build/Release+Asserts/bin/ld64.lld" -Wl,-dead_strip \
    -std=c++20 -O2 -fvisibility=hidden -Wall -Wextra -Werror \
    -I"$src" -isystem "$src/include" -isystem "$tls/public" \
    "$driver/PacketTests.cpp" "$dest/codec.o" "$src/iphonesimulator/libsframe.a" "$tls/libcrypto.a" \
    obj/modules/rtp_rtcp/librtp_rtcp_format.a obj/rtc_base/lib{checks,copy_on_write_buffer,refcount,stringutils,zero_memory}.a \
    obj/buildtools/third_party/libc++/libc++.a -o "$dest/packet"
xcrun simctl spawn "$id" "$dest/packet"
