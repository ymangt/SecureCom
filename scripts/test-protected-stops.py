"""Match historical role pairs and barriers at immediate and controlled stops.

The immediate arm has no drain. Each of its stops gets two results. Stopped
always has to pass. Delivery is complete, an explained tail or unexplained.
An explained tail is allowed and stays recorded as missing. Controlled arms
always require complete delivery. No frame from an old run can be attributed
from these new samples.
"""
from collections import Counter
import json
import os
from pathlib import Path
import runpy
from subprocess import run, STDOUT
import sys
from tempfile import mkdtemp
from uuid import UUID

SCRIPT = Path(__file__).resolve()
ROOT = SCRIPT.parents[1]
DRIVER = ROOT/"ProtectedMediaHarness/Integrated/rooms.mjs"
REPORT = SCRIPT.with_name("report-protected-matrix.py")
STARTUP = SCRIPT.with_name("test-protected-startup.py")
reader = runpy.run_path(str(REPORT))
require = reader["require"]
manifest = runpy.run_path(str(STARTUP))["manifest"]
# Caller then first approval. Two products previously differed on 12 delay-parking.
CASES = {"11": ["delay-receipt"],
         "12": ["defer", "delay-parking", "hold-receipt", "recover"],
         "21": ["delay-accepting", "delay-binding"], "22": ["delay-probes", "delay-ready"]}
ARMS = ("immediate", "observed", "external")
# Direct and packaged clients differed at End in these seven matrix cases, but
# have no clocks. Repeat the cases on the observer client, which has them.
TIMED = {"11": ["delay-tracking", "delay-confirming", "delay-activating", "delay-available"],
         "12": ["delay-binding"], "21": ["delay-pausing"], "22": ["delay-matching"]}
# Trials, then combinations of sender and generation.
COVERAGE = {"immediate": (16, 40), "observed": (16, 40), "external": (9, 22)}
# The longest measured send to receive on a settled simulator, and one frame.
# No case here plans a gap between the two stops.
TRANSIT_NS = 400_000
FRAME_NS = 20_000_000


def inputs(work):
    return manifest({SCRIPT, STARTUP, REPORT, *reader["inputs_for"](work, "observed"),
                     *reader["inputs_for"](work, "external")})


def jobs(folder):
    for pair, modes in CASES.items():
        for mode in modes:
            for arm in ARMS:
                yield arm, pair, mode, folder/f"{arm}-{pair}-{mode}.log"
    for pair, modes in TIMED.items():
        for mode in modes:
            for arm in ("immediate", "observed"):
                yield arm, pair, mode, folder/f"{arm}-{pair}-{mode}.log"


def samples(lines, mode):
    prefix = "retired "+mode+" "
    require(sum(line.startswith("retired ") for line in lines) == 1, "retirement count")
    record = next(line for line in lines if line.startswith("retired "))
    require(record.startswith(prefix), "retirement label")
    lines.remove(record)
    data = json.loads(record[len(prefix):])
    require(len(data) == 2, "retired endpoints")
    generations = 2 if mode in reader["RECOVERED"] else 1
    for endpoint in data:
        require(type(endpoint["generation"]) is int and endpoint["generation"] == generations and
                len(endpoint["callbacks"]) == generations,
                "retired generations")
        require(len(endpoint["final"]) == 6 and all(type(n) is int and n >= 0 for n in endpoint["final"]),
                "final counters")
        for g, counts in enumerate(endpoint["callbacks"], 1):
            require(type(counts["generation"]) is int and counts["generation"] == g and
                    all(type(counts[k]) is int and counts[k] > 0 for k in
                    ("captureCallbacks", "renderCallbacks")), "callback boundary")
    return data


def delivery(row):
    """Classify the recorded times again, independently of the driver."""
    lost = row["timing"]["lost"]
    if not lost:
        return "unexplained" if row["irregular"] else "complete"
    within = all(frame["beforeNs"] <= TRANSIT_NS and frame["afterNs"] <= FRAME_NS for frame in lost)
    return "explained" if row["tailOnly"] and within and row["irregular"] == row["unwritten"] else "unexplained"


def inspect(rows, endpoints):
    expected = [(g, slot) for g in range(1, endpoints[0]["generation"]+1) for slot in (1, 2)]
    require([(row["g"],row["slot"]) for row in rows] == expected, "generation order")
    for row in rows:
        require(all(type(row[key]) is int and row[key] >= 0 for key in
                    ("g", "slot", "captureCallbacks", "renderCallbacks", "encoded", "droppedBeforePacer",
                     "heldAtSource", "queueDrops", "sealAttempts", "gateRefusals", "submitted", "sealed",
                     "unsent", "sent", "serverWrites", "received", "inserted", "withheld", "unreceived",
                     "irregular", "unwritten")) and type(row["tailOnly"]) is bool, "packet totals")
        timing = row.get("timing")
        require(isinstance(timing, dict) and set(timing) == {"all", "missing", "localOverlap", "lost"},
                "stop timing")
        for key, field in (("all", "sent"), ("missing", "unreceived")):
            counts = timing[key]
            require(isinstance(counts, dict) and set(counts) == {"before", "overlap", "after"}
                    and all(type(n) is int and n >= 0 for n in counts.values())
                    and sum(counts.values()) == row[field], "handoff coverage")
        require(all(n <= timing["all"][label] for label, n in timing["missing"].items())
                and type(timing["localOverlap"]) is int
                and 0 <= timing["localOverlap"] <= row["sent"], "handoff order")
        lost = timing["lost"]
        require(all(set(frame) == {"beforeNs", "afterNs"} and all(type(n) is int for n in frame.values())
                    and frame["beforeNs"]+frame["afterNs"] <= 0 for frame in lost) and
                timing["missing"] == dict(before=sum(f["beforeNs"] > 0 for f in lost),
                                          overlap=sum(max(f.values()) <= 0 for f in lost),
                                          after=sum(f["afterNs"] > 0 for f in lost)), "lost frame times")
        require(row["delivery"] == delivery(row), "delivery result")
        g, slot = row["g"], row["slot"]
        tx, rx = endpoints[slot-1], endpoints[2-slot]
        require(row["captureCallbacks"] == tx["callbacks"][g-1]["captureCallbacks"] and
                row["renderCallbacks"] == rx["callbacks"][g-1]["renderCallbacks"], "callback match")
        if g == tx["generation"]:
            # Discards also include blank frames. Only the portion withheld
            # after the probe stage must appear in that aggregate.
            probes, discarded = rx["final"][3], rx["final"][5]
            require([row["sealed"], row["sent"]] == tx["final"][:2] and row["received"] == rx["final"][2]
                    and row["inserted"] == rx["final"][4] and probes >= 2
                    and probes <= row["withheld"] <= probes + discarded, "final endpoint snapshot")
        require(row["encoded"] == row["submitted"] + row["droppedBeforePacer"] and
                row["droppedBeforePacer"] == row["heldAtSource"] + row["queueDrops"] + row["gateRefusals"] and
                row["sealAttempts"] == row["gateRefusals"] + row["sealed"] and
                row["submitted"] == row["sealed"] == row["sent"] + row["unsent"] and
                row["sent"] == row["received"] + row["unreceived"] and
                row["unwritten"] <= min(row["irregular"], row["unreceived"]) and
                (row["irregular"] > 0 or row["sent"] == row["serverWrites"]) and
                row["received"] == row["withheld"] + row["inserted"] and row["inserted"] > 0 and
                row["withheld"] >= 2, "stop accounting")


def describe(row):
    """Report every missing frame in milliseconds from the other phone's stop."""
    times = []
    for frame in row["timing"]["lost"]:
        before, after = frame["beforeNs"]/1e6, frame["afterNs"]/1e6
        times.append(f"finished {before:.3f} ms before it began" if before > 0 else
                     f"started {after:.3f} ms after it finished" if after > 0 else "overlapped it")
    return "; ".join(times)


def verify(folder):
    files = [folder/"inputs.sha256", folder/"status.json", *(log for *_, log in jobs(folder))]
    require(set(folder.iterdir()) == {*files, folder/"results.sha256"} and
            (folder/"results.sha256").read_text() == manifest(files), "stop outputs")
    require((folder/"inputs.sha256").read_text() == inputs(folder.parent), "stop inputs")
    results = json.loads((folder/"status.json").read_text())
    require(set(results) == {log.name for *_, log in jobs(folder)}, "case list")
    totals = {arm: Counter() for arm in ARMS}
    failed = []
    for arm, pair, mode, log in jobs(folder):
        lines = log.read_text().splitlines()
        status = results[log.name]
        require(type(status) is int, "exit status")
        label = "external " if arm == "external" else "audit "
        audits = [s for s in lines if s.startswith(("audit ", "external "))]
        if status != 0:
            reasons = [s for s in lines if s.startswith(("check stopped ", "checkpoint ", "drain ", "Error:"))]
            print("Failed", arm, pair, mode, *reasons, sep="  ", flush=True)
            failed.append(log.name)
            if not audits:
                # The ledger refuses a late send or a late open before it reports.
                continue
        require(len(audits) == 1 and audits[0].startswith(label+mode+" "), log.name)
        rows = json.loads(audits[0].split(" ", 2)[2])["totals"]
        if arm != "external":
            endpoints = samples(lines, mode)
            inspect(rows, endpoints)
            for row in rows:
                if row["unreceived"]:
                    print("Missing", arm, pair, mode, "generation", row["g"], "from slot", row["slot"],
                          "relative to the other stop:", describe(row), flush=True)
            if status == 0:
                require(reader["positions"](lines[-2], pair) == [ep["final"] for ep in endpoints],
                        "retirement and terminal counters")
        summary = totals[arm]
        if arm == "immediate":
            require(all(row["heldAtSource"] == 0 for row in rows), "unexpected drain")
            outcomes = [row["delivery"] for row in rows]
            summary.update(outcomes)
            print("Immediate", pair, mode, "stopped passed, delivery", *outcomes, flush=True)
            if "unexplained" in outcomes:
                require(status == 1 and any(line.startswith("check stopped "+mode+" end ") and
                        line.endswith(" downstream-gap") for line in lines) and
                        not any(line.startswith(("duplex ", "trials ")) for line in lines), "original gap verdict")
            elif status == 0:
                require(lines[-1] == f"trials 1 {pair[0]} {pair[1]}" and
                        lines[-2].startswith("duplex "+mode+" "), "immediate completion")
        elif status == 0:
            require(lines.pop() == f"trials 1 {pair[0]} {pair[1]}", "controlled completion")
            report = dict(frames=Counter(), silenceIndicators=Counter(), sealUs=[], openUs=[],
                          firstUs=[], lastUs=[], maxCallbackUs=0, trials=0)
            reader["read_trials"](report, arm, pair, lines, {mode})
            require(report["trials"] == 1, "controlled verdict")
        summary["trials"] += 1
        summary["directions"] += len(rows)
        for row in rows:
            for key in ("submitted","sent","received","inserted","unsent","serverWrites","writes",
                        "unreceived","captureCallbacks","renderCallbacks"):
                if key in row:
                    summary[key] += row[key]
    for arm, summary in totals.items():
        print(arm, json.dumps(summary, sort_keys=True), flush=True)
    if failed:
        raise SystemExit("Stop checks failed: "+", ".join(failed))
    for arm, summary in totals.items():
        require((summary["trials"], summary["directions"]) == COVERAGE[arm], arm+" coverage")


def exercise(work, device):
    os.umask(0o077)
    run([sys.executable, "-B", SCRIPT.with_name("verify-protected-release.py"), work], cwd=ROOT, check=True)
    folder = Path(mkdtemp(prefix="stops.", dir=work))
    print(folder, flush=True)
    snapshot = inputs(work)
    (folder/"inputs.sha256").write_text(snapshot)
    results = {}
    for arm, pair, mode, log in jobs(folder):
        env = {k:v for k,v in os.environ.items() if not k.startswith(("SC_", "SIMCTL_CHILD_", "TEST_RUNNER_"))}
        env.update(SC_TEST_SUITE="0002", SC_INITIATOR=pair[0], SC_FIRST=pair[1], SC_STOP_CHECKS="1",
                   SC_TLS_ARCHIVES=str(work/"tls"), SC_PEER_BIN=str(work/"peer-checks"))
        if arm == "external":
            env.update(SC_PACKAGE="1", SC_EXTERNAL="1")
        else:
            env.update(SC_AUDIT="1")
            if arm == "immediate":
                env.update(SC_ABRUPT="1")
        with log.open("xb") as output:
            result = run(["bash", "scripts/node.sh", DRIVER, work, device, mode], stdout=output,
                         stderr=STDOUT, env=env, cwd=ROOT, timeout=90)
        results[log.name] = result.returncode
        print(arm, pair, mode, "exit", result.returncode, flush=True)
    require(inputs(work) == snapshot, "unchanged stop inputs")
    (folder/"status.json").write_text(json.dumps(results, sort_keys=True)+"\n")
    (folder/"results.sha256").write_text(manifest(folder.iterdir()))
    verify(folder)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--verify":
        verify(Path(sys.argv[2]).resolve(strict=True))
    elif len(sys.argv) == 3:
        exercise(Path(sys.argv[1]).resolve(strict=True), str(UUID(sys.argv[2])).upper())
    else:
        raise SystemExit("Expected a private build and disposable simulator UUID, or --verify and a run folder")
