"""Reject a changed WebRTC dependency graph or a mixed source checkout."""
import ast
from concurrent.futures import ThreadPoolExecutor
from hashlib import file_digest, sha256
import json
from pathlib import Path
import subprocess
import sys

def require(test, reason):
    if not test:
        raise SystemExit("Protected source verification failed for " + reason)

def git(path, *args):
    return subprocess.check_output(["git", "-C", path, *args], text=True).strip()

source = Path(sys.argv[1]).resolve() / "_source"
rtc = source / "webrtc"
tools = source / "depot_tools"
require(git(tools, "rev-parse", "HEAD") == "f16280dcfa3b87960a46ddd57f019f0f6a66c683", "depot_tools")
require(not git(tools, "status", "--porcelain", "-uno"), "depot_tools changes")
entries = ast.literal_eval((rtc / ".gclient_entries").read_text().split("=",1)[1].strip())
require(sha256(json.dumps(entries,sort_keys=True).encode()).hexdigest() ==
        "cd007c81c82d8037f71f3527eacc1a86e5e3328edaad287e53887872b0a539da", "gclient graph")

def checkout(name):
    path = rtc / name
    revision = "7c1a802ab4e0d74f28ee997678346b3e753ef42a" if name == "src" else entries[name].split("@")[-1]
    require(git(path, "rev-parse", "--show-toplevel") == str(path), name)
    require(git(path, "rev-parse", "HEAD") == revision, name)
    if name != "src":
        require(not git(path, "status", "--porcelain", "-uno"), name + " changes")
    else:
        untracked = set(git(path, "ls-files", "--others", "--exclude-standard").splitlines())
        require(untracked <= {"api/sc_protection.h"}, "unexpected untracked source")
        require(not (path / "api/sc_protection.h").is_symlink(), "linked fence")

repos = [n for n in entries if ":" not in n]
with ThreadPoolExecutor(4) as workers:
    list(workers.map(checkout, repos))

# Only the exact overlay is an acceptable dirty tree. On a fresh sync the
# recipe installs both parts after this first check.
base = Path(__file__).resolve().parents[1] / "SecureMedia/RTC"
delta = subprocess.check_output(["git","-C",rtc / "src","diff","--no-ext-diff","HEAD"])
fence = rtc / "src/api/sc_protection.h"
require(not delta or delta == (base / "webrtc.patch").read_bytes(), "WebRTC overlay")
if "--applied" in sys.argv[2:]:
    require(delta and fence.is_file() and fence.read_bytes() == (base / "Fence.hpp").read_bytes(),
            "complete applied protection")
for name, expected in {
    "buildtools/mac/gn":"e013c1b3521a32469f12eb5887eb4a83ece624bc6e58e8da48a951d72b8d90df",
    "third_party/ninja/ninja":"6c03e94e3ee141301a7e5151227508ac8cec05c12d79ed9240062a86a0e2d14f",
    "third_party/llvm-build/Release+Asserts/bin/clang":"3111d8b3759071dbcca3ff47c1ebb9051f882d0b73221a027a921fff87b36587",
    "third_party/llvm-build/Release+Asserts/bin/ld64.lld":"8dc3fdd997383ebb3dad98a302e4e2a0864061188e77bfe9c299dc50085b4096",
}.items():
    with (rtc / "src" / name).open("rb") as f:
        require(file_digest(f,"sha256").hexdigest() == expected, name)
print(f"Matched {len(repos)} checkouts, {len(entries)} dependency entries and four build tools")
