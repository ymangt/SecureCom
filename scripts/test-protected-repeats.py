"""Reproduce the two intermittent simulator failures on one private build."""
from collections import Counter
from hashlib import file_digest
import json
import os
from pathlib import Path
import runpy
from subprocess import run, STDOUT
import sys
from tempfile import mkdtemp
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT/"scripts"
DRIVER = ROOT/"ProtectedMediaHarness/Integrated/rooms.mjs"
READER = runpy.run_path(str(SCRIPTS/"report-protected-matrix.py"))
require = READER["require"]
SERIES = "markers smoke recover defer renew fragment smoke smoke smoke markers".split()


def hashes(paths):
    lines = []
    for p in sorted(paths):
        with p.open("rb") as f:
            lines.append(file_digest(f, "sha256").hexdigest()+"  "+str(p)+"\n")
    return "".join(lines)


def launch(work, device, logfile, modes, **settings):
    env = {k:v for k,v in os.environ.items() if not k.startswith("SC_")}
    env.update(SC_TEST_SUITE="0002", SC_FIRST="1", **settings)
    with logfile.open("xb") as output:
        run(["bash",SCRIPTS/"node.sh",DRIVER,work,device,*modes], check=True, cwd=ROOT,
            stdout=output, stderr=STDOUT, env=env)
    return read_log(logfile, len(modes), env["SC_INITIATOR"])


def read_log(logfile, count, initiator):
    lines = logfile.read_text().splitlines()
    expected = f"trials {count} {initiator} 1"
    require(lines and lines[-1] == expected, "repeat completion")
    return lines[:-1]


def check_camera(lines):
    require(len(lines)==128, "camera test verdicts")
    for i in range(0,len(lines),2):
        entries = []
        for line in lines[i:i+2]:
            tag, mode, *detail = line.split()
            require(mode=="tamper-binding", "camera regression case")
            entries.append([tag,*detail])
        READER["verdict"]("tamper-binding", entries, "2")
    print("64 fresh room pairs reached the binding check and refused altered data", flush=True)


def check_markers(lines):
    # The same ordered ten-call series previously lost three labels in its last call.
    data = dict(frames=Counter(), silenceIndicators=Counter(), sealUs=[], openUs=[],
                firstUs=[], lastUs=[], maxCallbackUs=0, trials=0)
    trial = []
    for line in lines:
        if line.startswith("phase "):
            continue
        trial.append(line)
        if line.startswith("duplex "):
            require(data["trials"] < len(SERIES), "extra repeated trial")
            expected = SERIES[data["trials"]]
            READER["read_trials"](data, "observed", "11", trial, {expected})
            trial.clear()
    require(not trial and data["trials"] == len(SERIES), "repeat order")
    markers = len(data["firstUs"]) * 50
    require(markers == 400, "repeat coverage")
    print(json.dumps({"receiverMarkers":markers, "trials":data["trials"], "frames":data["frames"],
                      "silenceIndicators":data["silenceIndicators"]}, sort_keys=True), flush=True)


def inputs(work):
    paths = {Path(__file__).resolve(), SCRIPTS/"report-protected-matrix.py"}
    for group in ("direct", "observed"):
        paths.update(READER["inputs_for"](work, group))
    return hashes(paths)


def results(dest):
    names = {"inputs.sha256", "camera.log", "series-1.log", "series-2.log", "series-3.log"}
    files = [f for f in dest.iterdir() if f.name!="results.sha256"]
    require({f.name for f in files}==names and all(f.is_file() and not f.is_symlink() for f in files),
            "repeat evidence inventory")
    return hashes(files)


def verify(dest):
    require((dest/"inputs.sha256").read_text()==inputs(dest.parent), "repeat inputs")
    require((dest/"results.sha256").read_text()==results(dest), "repeat checksums")
    check_camera(read_log(dest/"camera.log", 64, "2"))
    for i in range(1,4):
        check_markers(read_log(dest/f"series-{i}.log", len(SERIES), "1"))


def main(work, device):
    os.umask(0o077)
    dest = Path(mkdtemp(dir=work, prefix="repeats."))
    print(dest, flush=True)
    verifier = SCRIPTS/"verify-protected-release.py"
    run([sys.executable,"-B",verifier,work], check=True)
    run([sys.executable,"-B",verifier,"--audio-only",work/"protected-client",work/"observed-client"],check=True)
    before = inputs(work)
    (dest/"inputs.sha256").write_text(before)
    check_camera(launch(work,device,dest/"camera.log",["tamper-binding"]*64,SC_INITIATOR="2"))
    for i in range(3):
        check_markers(launch(work,device,dest/f"series-{i+1}.log",SERIES,
                             SC_INITIATOR="1",SC_AUDIT="1",SC_TRACE="1"))
    require(inputs(work)==before, "unchanged repeat inputs")
    (dest/"results.sha256").write_text(results(dest))


if __name__=="__main__":
    if len(sys.argv)!=3:
        raise SystemExit("Expected a private build directory and disposable simulator UUID")
    if sys.argv[1]=="--verify":
        verify(Path(sys.argv[2]).resolve(strict=True))
    else:
        main(Path(sys.argv[1]).resolve(strict=True), str(UUID(sys.argv[2])).upper())
