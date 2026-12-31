"""Restart a used simulator and call after a wait or at once. Synthetic SDK fixture only.

Calls that wait 30 seconds, and every next call, must meet every original
limit. The other four restarts call immediately. The playback of those four
calls is recorded and never passed. Every other check still applies to them.
"""
from collections import Counter
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
from subprocess import check_output, run, STDOUT
import sys
from tempfile import mkdtemp
from time import monotonic_ns, sleep
from uuid import UUID

SCRIPT = Path(__file__).resolve()
ROOT = SCRIPT.parents[1]
STARTUP = SCRIPT.with_name("test-protected-startup.py")
startup = runpy.run_path(str(STARTUP))
reader, require, manifest = startup["reader"], startup["require"], startup["manifest"]
WAIT_S = 30
# One call on the new simulator makes it a used one. Restart it eight times.
ROUNDS = ("new",)+("waited", "immediate")*4
CALLS = [(n, kind, call) for n, kind in enumerate(ROUNDS)
         for call in (("first",) if kind == "new" else ("first", "next"))]
OUTPUTS = {"inputs.sha256", "quiet.json", "runs.json", *(f"{n}-boot.log" for n in range(len(ROUNDS))),
           *(f"{n}-{call}.log" for n, _, call in CALLS)}
# Unrelated work that has distorted earlier timing on this Mac.
BUILDERS = {"xcodebuild", "swift-frontend", "swiftc", "clang", "clang++", "ld", "ninja", "llama-server", "ollama"}
SIM = ["xcrun", "simctl"]


def inputs(work):
    return manifest({SCRIPT, STARTUP, startup["REPORT"], *reader["inputs_for"](work, "sdk")})


def quiet():
    """Describe the Mac before the run. Nothing has been measured yet."""
    booted = json.loads(check_output([*SIM, "list", "devices", "booted", "-j"]))["devices"]
    running = {Path(name).name for name in check_output(["ps", "-Axo", "comm="], text=True).splitlines()}
    idle = re.findall(r"([\d.]+)% idle", check_output(["top", "-l", "2", "-n", "0", "-s", "5"], text=True))
    return dict(bootedSimulators=sum(map(len, booted.values())), builders=sorted(BUILDERS & running),
                acPower="AC Power" in check_output(["pmset", "-g", "batt"], text=True),
                idlePercent=float(idle[-1]), load=list(os.getloadavg()))


def is_quiet(state):
    return (state["bootedSimulators"] == 0 and not state["builders"] and state["acPower"] is True
            and state["idlePercent"] >= 80)


def timing(lines):
    """Measurements only. A late or missing label can leave no usable time."""
    def numbers(tag, index):
        rows = [line.split() for line in lines if line.startswith(tag+" ")]
        return [int(row[index]) for row in rows if row[index].lstrip("-").isdigit()]
    return dict(labels=numbers("markers", 2), sequenceMs=numbers("markers", 5),
                firstUs=numbers("markerLatencyUs", 3), lastUs=numbers("markerLatencyUs", 4),
                gapUs=max(numbers("callbackGapUs", 3), default=0))


def classify(lines, status):
    """Return passed, playback or failed. Only a call whose sole failure is playback gets the second."""
    lines = [line for line in lines if line]
    if status == 0:
        require(lines and lines[-1] == "trials 1 2 2", "restart completion")
        report = dict(firstUs=[], lastUs=[], maxCallbackUs=0, trials=0)
        reader["read_trials"](report, "sdk", "22", lines[:-1], {"recover"})
        return "passed"
    ends = [i for i, line in enumerate(lines) if line.startswith("playback recover ")]
    if (status != 1 or len(ends) != 1 or [s for s in lines if s.startswith("Error: ")] != ["Error: marker sequence"] or
            lines[ends[0]+1:][:1] != ["check stopped recover end [ 'closed', 'closed' ] "]):
        return "failed"
    known = ("source ", "markers ", "callbackGapUs ", "markerLatencyUs ", "unmatched marker ordinals ",
             "permittedSound ")
    measured = [line for line in lines[:ends[0]] if line.startswith(known[:4])]
    # A long list of unmatched labels can continue on indented lines.
    if (any(not line.startswith((*known, " ", "]")) for line in lines[:ends[0]]) or
            Counter(line.split()[0] for line in measured) != dict(source=4, markers=4, callbackGapUs=8, markerLatencyUs=4)):
        return "failed"
    rows = reader["positions"](lines[ends[0]], "22")
    if any(rows[1-i][2] > row[1] for i, row in enumerate(rows)):
        return "failed"
    return "playback"


def judge(kind, call, result):
    """Excuse playback only in a call made at once. The first call on the new simulator is preparation."""
    if result == "failed" or call == "next" or kind == "waited":
        return "passed" if result == "passed" else "failed"
    limits = "met" if result == "passed" else "missed"
    return ("preparation" if kind == "new" else "deferred to v0.6 phones")+", limits "+limits


def verify(dest):
    require({p.name for p in dest.iterdir()} == {*OUTPUTS, "results.sha256"}, "restart files")
    require((dest/"results.sha256").read_text() == manifest(dest/name for name in OUTPUTS), "restart results")
    require((dest/"inputs.sha256").read_text() == inputs(dest.parent), "restart inputs")
    require(is_quiet(json.loads((dest/"quiet.json").read_text())), "quiet Mac")
    for n in range(len(ROUNDS)):
        boot = (dest/f"{n}-boot.log").read_text()
        require(boot.startswith("Monitoring boot status for SecureCom-"+dest.name+" (") and
                "Booting device..." in boot and "isTerminal=YES" in boot and boot.rstrip().endswith("Finished"),
                "restart boot")
    rows = json.loads((dest/"runs.json").read_text())
    require([(row["round"], row["kind"], row["call"]) for row in rows] == CALLS, "restart order")
    failed, end = [], 0
    for row in rows:
        # Times count from the end of that round's own boot.
        start = row["startNs"]
        if row["call"] == "first":
            low, high = (WAIT_S*10**9, (WAIT_S+5)*10**9) if row["kind"] == "waited" else (0, 10**9)
            require(low <= start < high, "restart wait")
            end = 0
        require(all(type(row[key]) is int for key in ("exit", "startNs", "endNs")) and
                end <= start < row["endNs"], "restart timing")
        end = row["endNs"]
        name = f"{row['round']}-{row['call']}"
        lines = (dest/(name+".log")).read_text().splitlines()
        verdict = judge(row["kind"], row["call"], classify(lines, row["exit"]))
        if verdict == "failed":
            failed.append(name)
        print(name, row["kind"], verdict, json.dumps(timing(lines)), flush=True)
    require(not failed, "restart calls "+", ".join(failed))


def exercise(work):
    os.umask(0o077)
    state = quiet()
    if not is_quiet(state):
        raise SystemExit("Not started. The Mac is not quiet: "+json.dumps(state))
    verifier = SCRIPT.with_name("verify-protected-release.py")
    run([sys.executable, "-B", verifier, work], cwd=ROOT, check=True)
    run([sys.executable, "-B", verifier, "--audio-only", work/"sdk-probe-client", work/"protected-client"],
        cwd=ROOT, check=True)
    dest = Path(mkdtemp(prefix="restart.", dir=work))
    print(dest, flush=True)
    snapshot = inputs(work)
    (dest/"inputs.sha256").write_text(snapshot)
    (dest/"quiet.json").write_text(json.dumps(state)+"\n")
    env = {k:v for k,v in os.environ.items() if not k.startswith(("SC_", "SIMCTL_CHILD_", "TEST_RUNNER_"))}
    env.update(SC_TEST_SUITE="0002", SC_FIRST="2", SC_INITIATOR="2", SC_SDK_PROBES="1",
               SC_TLS_ARCHIVES=str(work/"tls"), SC_PEER_BIN=str(work/"peer-checks"))
    # Never accept an existing device ID. Only delete the device we created.
    name = "SecureCom-"+dest.name
    device = str(UUID(check_output([*SIM, "create", name, "com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation",
                                    "com.apple.CoreSimulator.SimRuntime.iOS-27-2"], text=True).strip())).upper()
    command = ["bash", "scripts/node.sh", "ProtectedMediaHarness/Integrated/rooms.mjs", work, device, "recover"]
    rows = []
    try:
        for n, kind in enumerate(ROUNDS):
            if n:
                run([*SIM, "shutdown", device], check=True)
            with (dest/f"{n}-boot.log").open("xb") as stream:
                run([*SIM, "bootstatus", device, "-b"], stdout=stream, stderr=STDOUT, check=True)
            boot = monotonic_ns()
            if kind == "waited":
                sleep(WAIT_S)
            for call in [c for i, _, c in CALLS if i == n]:
                with (dest/f"{n}-{call}.log").open("xb") as stream:
                    start = monotonic_ns()-boot
                    # Keep going after a failure. Every scheduled call runs once.
                    result = run(command, cwd=ROOT, env=env, stdout=stream, stderr=STDOUT)
                rows.append(dict(round=n, kind=kind, call=call, exit=result.returncode,
                                 startNs=start, endNs=monotonic_ns()-boot))
                (dest/"runs.json").write_text(json.dumps(rows, indent=2)+"\n")
                print(n, kind, call, "exit", result.returncode, flush=True)
    finally:
        plist = Path.home()/"Library/Developer/CoreSimulator/Devices"/device/"device.plist"
        require(plistlib.loads(plist.read_bytes())["name"] == name, "temporary simulator identity")
        run([*SIM, "shutdown", device])
        run([*SIM, "delete", device], check=True)
    require(inputs(work) == snapshot, "unchanged restart inputs")
    (dest/"results.sha256").write_text(manifest(dest/name for name in OUTPUTS))
    verify(dest)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("--run", "--verify"):
        raise SystemExit("Expected --run PRIVATE_BUILD or --verify RESTART_DIRECTORY")
    (exercise if sys.argv[1] == "--run" else verify)(Path(sys.argv[2]).resolve(strict=True))
