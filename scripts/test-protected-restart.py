"""Restart a used simulator and call after a wait or at once. Synthetic SDK fixture only.

Calls that wait 30 seconds, and every next call, must meet every original
limit. The other four restarts call immediately. The playback of those four
calls is recorded and never passed. Every other check still applies to them.
"""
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


UNMATCHED = "unmatched marker ordinals / duration in blocks "


def timing(lines):
    """Keep measured differences even on a failed or deferred call."""
    def numbers(tag, index):
        rows = [line.split() for line in lines if line.startswith(tag+" ")]
        return [int(row[index]) for row in rows if len(row) > index and row[index].isdecimal()]
    result = dict(labels=numbers("markers", 2), receivers=numbers("markers", 1),
                  wrongSource=numbers("markers", 3), orderErrors=numbers("markers", 4),
                  sequenceMs=numbers("markers", 5), sourceSpanUs=numbers("markerSpanUs", 3),
                  receiverSpanUs=numbers("markerSpanUs", 4), firstUs=numbers("markerLatencyUs", 3),
                  lastUs=numbers("markerLatencyUs", 4), gapUs=max(numbers("callbackGapUs", 3), default=0),
                  permittedSound=[line for line in lines if line.startswith("permittedSound ")])
    snapshots = [s for s in lines if s.startswith(("duplex recover ", "playback recover "))]
    if len(snapshots) == 1:
        rows = reader["positions"](snapshots[0], "22")
        result["sendMinusReceive"] = [r[1]-rows[1-i][2] for i, r in enumerate(rows)]
        result["excessSeals"] = [r[0]-r[1] for r in rows]
    return result


def delayed_playback(lines):
    """Prove a measured receiver timing miss without accepting a bad sequence."""
    ends = [i for i, line in enumerate(lines) if line.startswith("playback recover ")]
    require(len(ends) == 1, "playback verdict")
    end = ends[0]
    tail = lines[end+1:]
    require(tail and tail[0].rstrip() == "check stopped recover end [ 'closed', 'closed' ]" and
            tail.count("Error: marker sequence") == 1 and
            all(line.startswith(("file://", "    at ", "Node.js v")) or
                line.strip() in ("^", "Error: marker sequence",
                                 "throw Error(safe.includes(error.message)?error.message:'room verification');")
                for line in tail[1:]), "playback failure")
    report = dict(firstUs=[], lastUs=[], maxCallbackUs=0)
    rows = reader["positions"](lines[end], "22")
    reader["record_close"](report, "22", "recover", rows)
    reader["no_surplus"](report)

    records, long_runs = [], False
    i = 0
    while i < end:
        line = lines[i]
        if line.startswith(UNMATCHED):
            # Node can wrap its array over several lines. A diagnostic belongs
            # only to the receiver measurement immediately following it.
            raw = line[len(UNMATCHED):]
            i += 1
            while i < end and (lines[i].startswith(" ") or lines[i] == "]"):
                raw += lines[i]
                i += 1
            detail = json.loads(re.sub(r",\s*\]$", "]", raw))
            require(isinstance(detail, list) and i+1 < end, "playback details")
            line = lines[i]
            marker, gap = line.split(), lines[i+1].split()
            require(len(marker) == 7 and marker[0] == "markers" and len(gap) == 5 and
                    (detail or not 6860 <= int(marker[5]) <= 7150), "playback duration")
            previous, limit = -1, 0
            for run in detail:
                require(isinstance(run, list) and len(run) == 3 and all(type(v) is int for v in run),
                        "marker details")
                label, length, start = run
                # An in-range run listed by decodeMarkers is an order error.
                # A label with fewer than four confident windows is insufficient.
                require(previous < label < 50 and length > 19 and limit <= start and
                        start+length <= int(gap[4]), "marker duration")
                previous, limit = label, start+length
                long_runs = True
        words = line.split()
        if words and words[0] == "permittedSound":
            reader["read_permission"](report, "sdk", "22", words)
        else:
            records.append(words)
        i += 1
    missed = reader["read_markers"](report, records, 2, measure_delays=True)
    require(missed or long_runs, "no measured timing failure")


def classify(lines, status):
    """Only a fully measured timing failure can be considered for deferral."""
    lines = [line for line in lines if line]
    if status == 0:
        require(lines and lines[-1] == "trials 1 2 2", "restart completion")
        report = dict(firstUs=[], lastUs=[], maxCallbackUs=0, trials=0)
        reader["read_trials"](report, "sdk", "22", lines[:-1], {"recover"})
        return "passed"
    if status != 1:
        return "failed"
    try:
        delayed_playback(lines)
    except (SystemExit, ValueError, TypeError, IndexError):
        return "failed"
    return "playback"


def clocked_call(lines, status):
    """A slow source can hide equally slow playback from the delay limits."""
    # Match each elapsed interval to its own latency row. For a shared clock,
    # receiver span - source span must equal final delay - first delay.
    records, pairs = [], []
    for i, line in enumerate(lines):
        if not line.startswith("markerSpanUs "):
            records.append(line)
            continue
        span = line.split()
        delay = lines[i+1].split() if i+1 < len(lines) else []
        require(len(span) == len(delay) == 5 and delay[:3] == ["markerLatencyUs", *span[1:3]]
                and all(v.isdecimal() for v in span[3:]+delay[3:]), "restart clock records")
        source, receiver = map(int, span[3:])
        first, last = map(int, delay[3:])
        require(receiver-source == last-first, "restart clock agreement")
        # These independent first-to-last timestamps include pauses that the
        # detector's count of 10 ms audio windows cannot see.
        require(6_860_000 <= source <= 7_150_000 and 6_860_000 <= receiver <= 7_150_000,
                "elapsed playback")
        pairs.append(span[1:3])
    require(pairs == [[g, slot] for g in "12" for slot in "12"], "restart clock coverage")
    return classify(records, status)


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
    read_calls(dest)


def read_calls(dest):
    """Reconcile call records after the input and result inventories match."""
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
        try:
            verdict = judge(row["kind"], row["call"], clocked_call(lines, row["exit"]))
        except SystemExit as error:
            print(name, str(error), flush=True)
            verdict = "failed"
        if verdict == "failed":
            failed.append(name)
        print(name, row["kind"], verdict, json.dumps(timing(lines)), flush=True)
    require(not failed, "restart calls "+", ".join(failed))


def exercise(work):
    os.umask(0o077)
    # An old client will silently ignore the new optional request field.
    # Detect it before creating a device or using up the restart schedule.
    client = (work/"sdk-probe-client").read_bytes()
    require(all(name in client for name in (b"sc_fixture_begin_restart_transport", b"sc_fixture_end_restart_transport",
                                            b"sc_fixture_restart_renderer")),
            "restart fixture build")
    del client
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
    env.update(SC_TEST_SUITE="0002", SC_FIRST="2", SC_INITIATOR="2", SC_SDK_PROBES="1", SC_RESTART_CLOCK="1",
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
