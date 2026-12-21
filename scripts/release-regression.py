"""Drive the real Diagnostics Session and SwiftUI controls on an enrolled simulator pair."""
import argparse
import concurrent.futures
from contextlib import closing
import hashlib
import http.client
import socket
import json
import os
from pathlib import Path
import random
import select
import threading
import subprocess as sp
import tempfile
import time
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = "com.ymangt.SecureCom"


def enrollment_snapshot(private):
    # Only compare in memory. Neither contents nor fingerprints leave this process.
    result = []
    for profile in (private, private / "profiles" / "iphone17"):
        for name in ("state.json", "setup-codes.json"):
            path = profile / "approval-v2" / name
            try:
                if path.resolve(strict=True) != path or not path.is_file():
                    return None
                with path.open("rb") as source:
                    result.append(hashlib.sha256(source.read()).digest())
            except (OSError, RuntimeError):
                return None
    return tuple(result)


def enrollment_result(baseline, current):
    if not baseline or not current:
        return "inconclusive"
    return "pass" if baseline == current else "fail"


def results(ids):
    return sp.run(["bash", "scripts/node.sh", "scripts/release-results.mjs", *ids],
                  cwd=ROOT, text=True, stdout=sp.PIPE,
                  env=dict(os.environ, SC_REQUIRE_ACCEPTANCE="1", SC_VERIFY_RECOVERY="1", SC_VERIFY_RENEWAL="1"))


def accepted_trial(run_id, path):
    # Write even a failed result before checking its exit status. This runs
    # outside the retry loop, so an adverse measurement cannot be replaced.
    result = results([run_id])
    report = json.loads(result.stdout) if result.stdout else {"error": "No validated release result"}
    if (path / "enrollment-blocked").exists():
        report["teardown"] = "enrollment-blocked"
    if (path / "controller-failed").exists():
        report["controller"] = "failed"
    with (path / "results.json").open("x") as output:
        json.dump(report, output)
    if "teardown" in report:
        raise RuntimeError("Enrollment continuity lost during teardown. Batch stopped.")
    if result.returncode:
        print(result.stdout, flush=True)
        raise RuntimeError("Release checks did not pass. Inspect the retained trial.")
    if "controller" in report:
        raise RuntimeError("Controller verification failed. Inspect the private session.log")
    trial = report["trials"][0]
    if trial["security"]["status"] != "pass" or trial["performance"]["status"] != "pass":
        raise RuntimeError("Missing release acceptance")
    return dict(trial, run=run_id)


class Trial:
    def __init__(self, parent, scenario, variant, index):
        self.path = parent / f"{scenario}-{variant}-{index}"
        self.path.mkdir(mode=0o700)
        self.scenario = scenario
        self.variant = variant
        self.devices = {s: str(UUID(os.environ["SC_TEST_" + s])).upper() for s in "AB"}
        if self.devices["A"] == self.devices["B"]:
            raise ValueError("Choose two distinct enrolled simulator devices")
        self.exe = Path(os.environ["SC_AXE_BIN"]).resolve(strict=True)

    def event(self, phone, name):
        print(phone, name, flush=True)
        with (self.path / "driver.log").open("a") as log:
            log.write(f"{int(time.time()*1000)} {phone} {name}\n")

    def axe(self, phone, *args):
        return sp.check_output([self.exe, *args, "--udid", self.devices[phone]],
                               text=True, timeout=14, stderr=sp.DEVNULL)

    def observe(self, phone, operation="read", control="", version=0):
        # One private, local reader per launch. Only recognized states and
        # enabled control tokens leave Diagnostics. Never request an AX tree
        # for a normal call screen or treat an unavailable read as a result.
        return self.request(dict(action="observation", run=self.run_id, source=phone,
                                 operation=operation, after=self.after[phone], control=control, version=version))

    def request(self, request, timeout=3):
        root = Path(os.environ.get("SC_LIBRARY", Path.home() / "Library/Application Support/SecureCom Diagnostics"))
        with closing(http.client.HTTPConnection("localhost", timeout=timeout)) as client:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
                connection.settimeout(timeout)
                connection.connect(str(root / "controller.sock"))
                client.sock = connection
                client.request("POST", "/", json.dumps(request))
                result = json.loads(client.getresponse().read(4096))
        if "error" in result:
            raise RuntimeError("Observer bridge unavailable. Check the Diagnostics helper version.")
        return result

    @staticmethod
    def token(label):
        if label.startswith("Start call with"):
            return "start"
        return {"Approve": "approve", "Join Audio": "join", "Hang Up": "hangup",
                "Live": "live", "Mic off · Waiting for peer audio": "paused",
                "app switcher": "switcher"}[label]

    def wait(self, phone, label, timeout=28, reserve=False):
        end = time.monotonic() + timeout
        key = self.token(label)
        while time.monotonic() < end:
            hit = self.observe(phone)
            if key in hit.get("controls" if key not in ("live", "paused") else "states", []):
                if not reserve or self.observe(phone, "reserve", key, hit["version"]):
                    self.event(phone, "observed " + label)
                    return hit["version"]
            time.sleep(.10)
        raise TimeoutError(f"{phone} did not show {label}")

    def both(self, label):
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            list(pool.map(lambda i: self.wait(i, label), "AB"))

    def advance(self, phone, label):
        key = self.token(label)
        for _ in range(3):
            version = self.wait(phone, label, 12, reserve=True)
            try:
                # Simulator tapAt can report success without delivering the tap.
                # Use touch down/up and still require fresh UI evidence.
                self.axe(phone, "tap", "--label", label, "--element-type", "Button",
                         "--tap-style", "physical",
                         "--wait-timeout", "2", "--post-delay", "0.25")
                self.event(phone, "tapped " + label)
            except sp.SubprocessError:
                self.event(phone, "verifying uncertain tap")
            finally:
                self.after[phone] = int(time.time() * 1000)
                self.observe(phone, "release", version=version)
            # Allow a fresh read after two 4.2 s observer timeouts and their
            # backoffs. This only bounds the wait, never the acceptance checks.
            end = time.monotonic() + 16
            unchanged = set()
            while time.monotonic() < end:
                hit = self.observe(phone)
                if hit.get("states"):
                    if key not in hit["controls"]:
                        return
                    unchanged.add(hit["version"])
                    if len(unchanged) >= 2:
                        break
                time.sleep(.12)
            if len(unchanged) < 2:
                raise RuntimeError("Cannot verify current controls")
            self.event(phone, "control still present after tap")
        raise RuntimeError("Control did not advance: " + label)

    def marker(self, name, timeout):
        end = time.monotonic() + timeout
        while time.monotonic() < end and self.session.poll() is None:
            if (self.path / name).exists():
                return
            time.sleep(.3)
        raise TimeoutError("Diagnostics did not signal " + name)

    def mark_running(self):
        processes = sp.check_output(["xcrun", "simctl", "spawn", self.devices["B"],
                                     "launchctl", "list"], text=True, timeout=6)
        return BUNDLE + "[" in processes

    def interrupt(self):
        version = self.wait("B", "app switcher", 9, reserve=True)
        try:
            self.dismiss()
        finally:
            self.observe("B", "release", version=version)
        self.after["A"] = self.after["B"] = int(time.time() * 1000)
        time.sleep(4)
        self.wait("A", "Mic off · Waiting for peer audio", 7)
        (self.path / "reopen").touch()
        self.marker("reopened", 35)
        self.wait("B", "Join Audio", 10)
        time.sleep(1)
        self.advance("B", "Join Audio")
        self.both("Live")
        time.sleep(4)

    def dismiss(self):
        if not self.mark_running():
            raise RuntimeError("SecureCom must be live on B")
        self.event("B", "entering app switcher")
        def card_at_swipe(node):
            if node.get("AXLabel") == "SecureCom" and node.get("type") == "GenericElement":
                frame = node["frame"]
                return (frame["x"] < 220 < frame["x"] + frame["width"] and
                        frame["y"] < 532 < 622 < frame["y"] + frame["height"] and frame["height"] > 350)
            return any(card_at_swipe(c) for c in node.get("children", []))

        for _ in range(2):
            self.axe("B", "batch", "--step", "button home", "--step", "sleep 0.08",
                     "--step", "button home")
            time.sleep(1.2)
            view = json.loads(self.axe("B", "describe-ui"))[0]
            if view.get("AXLabel") != "SecureCom" and card_at_swipe(view):
                break
            if view.get("AXLabel") != "SecureCom":
                raise RuntimeError("Could not verify the SecureCom app card at the swipe location")
        else:
            raise RuntimeError("SecureCom remained in the foreground")
        # Independently timestamp the kernel exit notification. A process
        # poll can land hundreds of milliseconds after the mic is already off.
        # Keep this timestamp private and never save the process identifier.
        processes = sp.check_output(["ps", "-axo", "pid,comm"], text=True)
        ids = [int(row.split()[0]) for row in processes.splitlines()
               if self.devices["B"] in row and row.endswith("/SecureCom.app/SecureCom")]
        if len(ids) != 1:
            raise RuntimeError("Could not uniquely identify the returning simulator app")
        done = threading.Event()
        with closing(select.kqueue()) as queue, concurrent.futures.ThreadPoolExecutor(1) as pool:
            watch = select.kevent(ids[0], filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD |
                                  select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT)
            queue.control([watch], 0, 0)

            def timestamp_exit():
                while not done.is_set():
                    updates = queue.control(None, 1, .25)
                    if updates and updates[0].fflags & select.KQ_NOTE_EXIT:
                        self.event("B", "process exit notification")
                        return True
                return False

            ended = pool.submit(timestamp_exit)
            try:
                self.flick_card(card_at_swipe)
                if not ended.result(timeout=3):
                    raise RuntimeError("Missing simulator exit notification")
            finally:
                done.set()
        self.event("B", "process absent")

    def flick_card(self, card_at_swipe):
        for attempt in range(2):
            if attempt:
                # On a busy simulator AXe can report a successful swipe while
                # the card never moved. Recheck its identity before touching it.
                view = json.loads(self.axe("B", "describe-ui"))[0]
                if not self.mark_running():
                    break
                if view.get("AXLabel") == "SecureCom" or not card_at_swipe(view):
                    raise RuntimeError("Cannot verify the app card for a second flick")
                self.event("B", "repeat flick on verified SecureCom card")
            else:
                self.event("B", "flick app card")
            # Continuous motion from the verified card center also works when
            # the simulator drops a short swipe. Never force-terminate instead.
            self.axe("B", "drag", "--start-x", "220", "--start-y", "532",
                     "--end-x", "220", "--end-y", "8", "--duration", "0.32", "--steps", "24")
            for _ in range(6):
                if not self.mark_running():
                    break
                time.sleep(.4)
            if not self.mark_running():
                break
        else:
            raise RuntimeError("B did not exit")

    def run(self, baseline):
        first, second = ("A", "B") if self.scenario == "A" else ("B", "A")
        note = ("A · John calls Mark · Mark hangs up" if first == "A"
                else "B · Mark calls John · force quit and rejoin Mark · John hangs up")
        env = dict(os.environ, SC_RELEASE_BENCHMARK="1", SC_HUB_TEST=str(self.path),
                   SC_HUB_VARIANT=self.variant, SC_HUB_REOPEN=first, SC_HUB_NOTE=note)
        print(self.path, flush=True)
        with (self.path / "session.log").open("w") as log:
            self.session = sp.Popen(["swift", "test", "--package-path", "DiagnosticsMac",
                                     "--filter", "DeviceHubTests.testEnrolledPairThroughDiagnostics"],
                                    cwd=ROOT, env=env, stdout=log, stderr=sp.STDOUT)
            try:
                self.marker("started", 730)
                self.run_id = (self.path / "started").read_text().strip()
                self.after = {"A": 0, "B": 0}
                self.both("Start call with")
                # Leave a durable boundary for retries AND --resume, even if
                # the runner dies during a tap or before it can save a verdict.
                (self.path / "call-attempted").touch(exist_ok=False)
                self.advance(first, "Start call with " + ("Mark" if first == "A" else "John"))
                self.advance(first, "Approve")
                self.advance(second, "Approve")
                self.both("Live")
                # Leave a full, comparable 7 s CPU window even with rapid Live.
                time.sleep(7)
                if first == "B":
                    self.interrupt()
                self.advance(second, "Hang Up")
                self.both("Start call with")
                time.sleep(4)
                continuity = enrollment_result(baseline, enrollment_snapshot(ROOT / "Backend/private"))
                reply = self.request(dict(action="releaseCheck", run=self.run_id, enrollment=continuity), timeout=20)
                if not reply.get("recorded"):
                    raise RuntimeError("Release observations unavailable")
            finally:
                (self.path / "ended").touch()
                status = self.session.wait(timeout=120)
        if status or "testEnrolledPairThroughDiagnostics]' passed" not in (self.path / "session.log").read_text():
            (self.path / "controller-failed").touch()
        return (self.path / "started").read_text()


def execute_trial(folder, scenario, variant, index, repeat, retries):
    seq = index
    while (folder / f"{scenario}-{variant}-{seq}").exists():
        prior = folder / f"{scenario}-{variant}-{seq}"
        if (prior / "call-attempted").exists() or (prior / "enrollment-blocked").exists():
            raise RuntimeError("Unaccepted trial retained. Review it before starting a new batch.")
        seq += repeat
    private = ROOT / "Backend/private"
    baseline = enrollment_snapshot(private)
    if baseline is None:
        raise RuntimeError("Cannot confirm both simulator enrollment profiles. No trial started.")
    for attempt in range(retries + 1):
        driver = Trial(folder, scenario, variant, seq)
        try:
            try:
                run_id = driver.run(baseline)
            finally:
                if enrollment_result(baseline, enrollment_snapshot(private)) != "pass":
                    (driver.path / "enrollment-blocked").touch()
        except (RuntimeError, TimeoutError, sp.SubprocessError, ValueError):
            if (attempt >= retries or (driver.path / "call-attempted").exists()
                    or (driver.path / "enrollment-blocked").exists()
                    or not (driver.path / "ended").exists() or driver.session.poll() is None):
                raise
            print("Retrying setup only", driver.path.name, flush=True)
            seq += repeat
            time.sleep(2)
            continue
        return accepted_trial(run_id, driver.path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repeat", type=int, default=1, choices=range(1, 101))
    parser.add_argument("--scenario", choices=["A", "B", "both"], default="both")
    parser.add_argument("--variant", choices=["standard", "instrumented", "both"], default="standard")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--retries", type=int, default=0, choices=range(4))
    parser.add_argument("--resume", type=Path, help="Private interrupted batch directory")
    args = parser.parse_args()
    os.umask(0o077)
    folder = args.resume or Path(tempfile.mkdtemp(prefix="sc-trials.", dir="/private/tmp"))
    if folder.resolve().parent != Path("/private/tmp") or folder.is_symlink() or folder.stat().st_uid != os.getuid() or folder.stat().st_mode & 0o077:
        raise ValueError("Use an owner-only batch directory in /private/tmp")
    options = dict(seed=args.seed, repeat=args.repeat, variant=args.variant, scenario=args.scenario)
    spec = folder / "plan.json"
    if args.resume:
        if json.loads(spec.read_text()) != options:
            raise ValueError("Batch parameters changed")
    else:
        spec.write_text(json.dumps(options))
    print("Batch", folder, flush=True)
    rng = random.Random(args.seed)
    ids = []
    images = {}
    for index in range(args.repeat):
        order = [(s, v) for s in ("AB" if args.scenario == "both" else args.scenario)
                 for v in (["instrumented", "standard"] if args.variant == "both" else [args.variant])]
        rng.shuffle(order)
        for scenario, variant in order:
            done = folder / f"{index}-{scenario}-{variant}.json"
            if done.exists():
                trial = json.loads(done.read_text())
                if trial.get("security", {}).get("status") != "pass" or results([trial["run"]]).returncode:
                    raise RuntimeError("Saved trial has no current release acceptance")
            else:
                trial = execute_trial(folder, scenario, variant, index, args.repeat, args.retries)
                with done.open("x") as f:
                    json.dump(trial, f)
            if trial["variant"] != variant or trial["scenario"] != scenario or trial["run"] in ids:
                raise RuntimeError("Unexpected trial identity")
            if images.setdefault(variant, trial["image"]) != trial["image"]:
                raise RuntimeError("App image changed during the batch")
            ids.append(trial["run"])
            print(f"Verified {len(ids)} · test {trial['test']:04d} · {scenario} {variant}", flush=True)
    # A failed safety check must stop the comparison, never trigger a retry
    # that would replace a valid but concerning measurement.
    summary = results(ids)
    print(summary.stdout, flush=True)
    summary.check_returncode()


if __name__ == "__main__":
    main()
