"""One fresh boot and its next trial. Only the synthetic SDK fixture runs."""
from hashlib import file_digest
import json
import os
from pathlib import Path
import plistlib
import runpy
from subprocess import check_output, run, STDOUT
import sys
from tempfile import mkdtemp
from time import monotonic_ns
from uuid import UUID

SCRIPT = Path(__file__).resolve()
ROOT = SCRIPT.parents[1]
REPORT = SCRIPT.with_name("report-protected-matrix.py")
reader = runpy.run_path(str(REPORT))
require = reader["require"]
ARMS = ("cold", "warm")
OUTPUTS = ("inputs.sha256", "boot.log", "cold.log", "warm.log", "runs.json")


def manifest(paths):
    lines = []
    for path in sorted(paths):
        require(path.is_file() and not path.is_symlink(), "startup file")
        with path.open("rb") as stream:
            lines.append(file_digest(stream, "sha256").hexdigest()+"  "+str(path)+"\n")
    return "".join(lines)


def inputs(work):
    return manifest([SCRIPT, REPORT, *reader["inputs_for"](work, "sdk")])


def verify(dest):
    require({p.name for p in dest.iterdir()} == {*OUTPUTS, "results.sha256"}, "startup files")
    require((dest/"results.sha256").read_text() == manifest(dest/name for name in OUTPUTS),
            "startup results")
    require((dest/"inputs.sha256").read_text() == inputs(dest.parent), "startup inputs")
    boot = (dest/"boot.log").read_text()
    require(boot.startswith("Monitoring boot status for SecureCom-"+dest.name+" (") and
            "Booting device..." in boot and "isTerminal=YES" in boot and boot.rstrip().endswith("Finished"),
            "fresh boot")
    rows = json.loads((dest/"runs.json").read_text())
    require([row["arm"] for row in rows] == list(ARMS), "startup order")
    failed = []
    end = 0
    for row in rows:
        arm = row["arm"]
        require(all(type(row[key]) is int for key in ("exit", "startNs", "endNs")) and
                end <= row["startNs"] < row["endNs"], "startup timing")
        end = row["endNs"]
        lines = (dest/(arm+".log")).read_text().splitlines()
        if row["exit"] != 0:
            print(arm, "failed with exit", row["exit"], flush=True)
            failed.append(arm)
            continue
        require(lines and lines[-1] == "trials 1 2 2", arm+" completion")
        trial = dict(firstUs=[], lastUs=[], maxCallbackUs=0, trials=0)
        reader["read_trials"](trial, "sdk", "22", lines[:-1], {"recover"})
        print(arm, "passed, 200 receiver labels, max first/last delays (µs)",
              max(trial["firstUs"]), max(trial["lastUs"]), flush=True)
    require(not failed, "startup trials "+", ".join(failed))


def compare(work):
    os.umask(0o077)
    verifier = SCRIPT.with_name("verify-protected-release.py")
    run([sys.executable, "-B", verifier, work], cwd=ROOT, check=True)
    run([sys.executable, "-B", verifier, "--audio-only", work/"sdk-probe-client",
         work/"protected-client"], cwd=ROOT, check=True)
    dest = Path(mkdtemp(prefix="startup.", dir=work))
    print(dest, flush=True)
    (dest/"inputs.sha256").write_text(inputs(work))
    env = {k:v for k,v in os.environ.items() if not k.startswith(("SC_", "TEST_RUNNER_"))}
    env.update(SC_TEST_SUITE="0002", SC_FIRST="2", SC_INITIATOR="2", SC_SDK_PROBES="1", SC_STARTUP_CHECKS="1",
               SC_TLS_ARCHIVES=str(work/"tls"), SC_PEER_BIN=str(work/"peer-checks"))
    # Never accept an existing device ID. Only delete the device we created.
    sim = ["xcrun", "simctl"]
    name = "SecureCom-"+dest.name
    device = str(UUID(check_output([*sim, "create", name, "com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation",
                                    "com.apple.CoreSimulator.SimRuntime.iOS-27-2"], text=True).strip())).upper()
    try:
        command = ["bash", "scripts/node.sh", "ProtectedMediaHarness/Integrated/rooms.mjs",
                   work, device, "recover"]
        rows = []
        with (dest/"boot.log").open("xb") as stream:
            run([*sim, "bootstatus", device, "-b"], stdout=stream, stderr=STDOUT, check=True)
        boot = monotonic_ns()
        for arm in ARMS:
            with (dest/(arm+".log")).open("xb") as stream:
                start = monotonic_ns()-boot
                # A failed first trial is still followed by the warm control.
                result = run(command, cwd=ROOT, env=env, stdout=stream, stderr=STDOUT)
            rows.append(dict(arm=arm, exit=result.returncode, startNs=start, endNs=monotonic_ns()-boot))
            (dest/"runs.json").write_text(json.dumps(rows, indent=2)+"\n")
        (dest/"results.sha256").write_text(manifest(dest/name for name in OUTPUTS))
    finally:
        plist = Path.home()/"Library/Developer/CoreSimulator/Devices"/device/"device.plist"
        require(plistlib.loads(plist.read_bytes())["name"] == name, "temporary simulator identity")
        run([*sim, "shutdown", device])
        run([*sim, "delete", device], check=True)
    verify(dest)


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("--run", "--verify"):
        raise SystemExit("Expected --run PRIVATE_BUILD or --verify STARTUP_DIRECTORY")
    (compare if sys.argv[1] == "--run" else verify)(Path(sys.argv[2]).resolve(strict=True))
