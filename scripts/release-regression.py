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
PLAN_VERSION = 2
READER_VERSION = 3

# (caller, app to dismiss, operator description). The other participant ends the call.
SCENARIOS = {
    "A": ("A", None, "John calls Mark · Mark hangs up"),
    "B": ("B", "B", "Mark calls John · force quit and rejoin Mark · John hangs up"),
    "C": ("B", None, "Mark calls John · John hangs up"),
    "D": ("A", "A", "John calls Mark · force quit and rejoin John · Mark hangs up"),
    "E": ("A", None, "John approves · Mark declines"),
    "F": ("B", "B", "Mark quits · John hangs up before Mark reopens"),
}
EXTRA = [("C", "instrumented"), ("D", "instrumented"), ("E", "instrumented"), ("F", "instrumented")]


def simctl(*args):
    return sp.check_output(["xcrun", "simctl", *args], timeout=120, text=True, stderr=sp.DEVNULL)


def fresh_pair(ids, pairs, state):
    # A fresh simulator boot clears observer history without erasing app data.
    # Validate the entire pair before touching either device. Never use "all".
    selected = [p for p in pairs if p["id"] == "iphone17"]
    if (len(selected) != 1 or ids != [selected[0]["john"], selected[0]["mark"]] or
            len(set(ids)) != 2 or state.get("ready") is not False or state.get("serviceBoot") or
            state.get("error") or not isinstance(state.get("runs"), list) or
            any(not run.get("stop") for run in state["runs"])):
        raise RuntimeError("Fresh boot requires the idle, enrolled iPhone 17 pair and stopped Diagnostics.")
    devices = json.loads(simctl("list", "devices", "available", "--json"))["devices"]
    statuses = {d["udid"]: d["state"] for group in devices.values() for d in group}
    if any(statuses.get(key) not in ("Booted", "Shutdown") for key in ids):
        raise RuntimeError("Both test simulators must be available before a fresh boot.")
    for key in ids:
        if statuses[key] == "Booted":
            simctl("shutdown", key)
    # The existing Diagnostics launcher boots the selected devices on demand.


def prepare_fresh_pair():
    if enrollment_snapshot(ROOT / "Backend/private") is None:
        raise RuntimeError("Missing simulator enrollment. No devices restarted.")
    ids = [str(UUID(os.environ["SC_TEST_" + phone])).upper() for phone in "AB"]
    status = sp.check_output(["bash", "scripts/node.sh", "DiagnosticsCollector/controller.mjs"],
                             cwd=ROOT, input='{"action":"status"}', text=True, timeout=30)
    state = json.loads(status)
    fresh_pair(ids, state.get("pairs", []), state)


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


def results(ids, *, expanded=False):
    flags = [f"--v{READER_VERSION}"]
    if expanded:
        flags.append("--expanded")
    return sp.run(["bash", "scripts/node.sh", "scripts/release-results.mjs", *flags, *ids],
                  cwd=ROOT, text=True, stdout=sp.PIPE,
                  env=dict(os.environ, SC_REQUIRE_ACCEPTANCE="1", SC_VERIFY_RECOVERY="1", SC_VERIFY_RENEWAL="1"))


def verified_rows(report, ids):
    rows = report.get("trials", [])
    if len(rows) != len(ids):
        raise RuntimeError("Unexpected number of validated trials")
    for row, run_id in zip(rows, ids):
        if (row.get("run") != run_id or row.get("readerVersion") != READER_VERSION or
                not all(row.get(k) for k in ("test", "revision", "revisionDigest", "image", "variant", "scenario")) or
                any(row.get(k, {}).get("status") != "pass" for k in ("security", "performance"))):
            raise RuntimeError("Missing release acceptance or trial identity")
    return rows


def revalidate(saved, *, expanded):
    ids = [row["run"] for row in saved]
    result = results(ids, expanded=expanded)
    if result.returncode or verified_rows(json.loads(result.stdout), ids) != saved:
        raise RuntimeError("Saved trial changed or lost release acceptance. Inspect the retained batch.")
    return result.stdout


def accepted_trial(run_id, path, *, expanded=False):
    # Write even a failed result before checking its exit status. This runs
    # outside the retry loop, so an adverse measurement cannot be replaced.
    result = results([run_id], expanded=expanded)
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
    return verified_rows(report, [run_id])[0]


class Trial:
    def __init__(self, parent, scenario, variant, index, *, show_windows=True, expanded=False):
        self.path = parent / f"{scenario}-{variant}-{index}"
        self.path.mkdir(mode=0o700)
        self.scenario = scenario
        self.variant = variant
        self.show_windows = show_windows
        self.expanded = expanded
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
        request = dict(action="observation", run=self.run_id, source=phone,
                       operation=operation, after=self.after[phone], control=control, version=version)
        if self.expanded and operation == "release" and control in ("join", "approve"):
            request["transition"] = True
        return self.request(request)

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
        return {"Decline": "decline", "Approve": "approve", "Join Audio": "join", "Hang Up": "hangup",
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
                self.observe(phone, "release", key, version=version)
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

    def running(self, phone):
        processes = sp.check_output(["xcrun", "simctl", "spawn", self.devices[phone],
                                     "launchctl", "list"], text=True, timeout=6)
        return BUNDLE + "[" in processes

    def interrupt(self, phone, peer):
        version = self.wait(phone, "app switcher", 9, reserve=True)
        try:
            self.dismiss(phone)
        finally:
            self.observe(phone, "release", version=version)
        self.after["A"] = self.after["B"] = int(time.time() * 1000)
        time.sleep(4)
        self.wait(peer, "Mic off · Waiting for peer audio", 7)
        if self.scenario == "F":
            self.advance(peer, "Hang Up")
            self.wait(peer, "Start call with")
            if self.running(phone):
                raise RuntimeError("Dismissed app restarted before the hangup was confirmed")
        (self.path / "reopen").touch()
        self.marker("reopened", 35)
        if self.scenario == "F":
            return
        self.wait(phone, "Join Audio", 10)
        time.sleep(1)
        self.advance(phone, "Join Audio")
        self.both("Live")
        time.sleep(4)

    def dismiss(self, phone):
        if not self.running(phone):
            raise RuntimeError("SecureCom must be live on the selected simulator")
        self.event(phone, "entering app switcher")
        def card_at_swipe(node):
            if node.get("AXLabel") == "SecureCom" and node.get("type") == "GenericElement":
                frame = node["frame"]
                return (frame["x"] < 220 < frame["x"] + frame["width"] and
                        frame["y"] < 532 < 622 < frame["y"] + frame["height"] and frame["height"] > 350)
            return any(card_at_swipe(c) for c in node.get("children", []))

        for _ in range(2):
            self.axe(phone, "batch", "--step", "button home", "--step", "sleep 0.08",
                     "--step", "button home")
            time.sleep(1.2)
            view = json.loads(self.axe(phone, "describe-ui"))[0]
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
               if self.devices[phone] in row and row.endswith("/SecureCom.app/SecureCom")]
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
                        self.event(phone, "process exit notification")
                        return True
                return False

            ended = pool.submit(timestamp_exit)
            try:
                self.flick_card(phone, card_at_swipe)
                if not ended.result(timeout=3):
                    raise RuntimeError("Missing simulator exit notification")
            finally:
                done.set()
        self.event(phone, "process absent")

    def flick_card(self, phone, card_at_swipe):
        for attempt in range(2):
            if attempt:
                # On a busy simulator AXe can report a successful swipe while
                # the card never moved. Recheck its identity before touching it.
                view = json.loads(self.axe(phone, "describe-ui"))[0]
                if not self.running(phone):
                    break
                if view.get("AXLabel") == "SecureCom" or not card_at_swipe(view):
                    raise RuntimeError("Cannot verify the app card for a second flick")
                self.event(phone, "repeat flick on verified SecureCom card")
            else:
                self.event(phone, "flick app card")
            # Continuous motion from the verified card center also works when
            # the simulator drops a short swipe. Never force-terminate instead.
            self.axe(phone, "drag", "--start-x", "220", "--start-y", "532",
                     "--end-x", "220", "--end-y", "8", "--duration", "0.32", "--steps", "24")
            for _ in range(6):
                if not self.running(phone):
                    break
                time.sleep(.4)
            if not self.running(phone):
                break
        else:
            raise RuntimeError("Selected app did not exit")

    def drive_call(self):
        first, quit_phone, _ = SCENARIOS[self.scenario]
        second = "B" if first == "A" else "A"
        self.advance(first, "Start call with " + ("Mark" if first == "A" else "John"))
        self.advance(first, "Approve")
        if self.scenario == "E":
            self.advance(second, "Decline")
            return
        self.advance(second, "Approve")
        self.both("Live")
        time.sleep(7)  # Comparable CPU window even with rapid Live.
        if quit_phone:
            self.interrupt(quit_phone, second)
        if self.scenario != "F":
            self.advance(second, "Hang Up")

    def run(self, baseline):
        _, quit_phone, description = SCENARIOS[self.scenario]
        note = f"{self.scenario} · {description}"
        env = dict(os.environ, SC_RELEASE_BENCHMARK="1", SC_HUB_TEST=str(self.path),
                   SC_HUB_WINDOWS="1" if self.show_windows else "0",
                   SC_HUB_VARIANT=self.variant, SC_HUB_REOPEN=quit_phone or "", SC_HUB_NOTE=note)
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
                self.drive_call()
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


def execute_trial(folder, scenario, variant, index, repeat, retries, *, show_windows=True, expanded=False):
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
        driver = Trial(folder, scenario, variant, seq, show_windows=show_windows, expanded=expanded)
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
        return accepted_trial(run_id, driver.path, expanded=expanded)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repeat", type=int, default=1, choices=range(1, 101))
    parser.add_argument("--expanded", action="store_true", help="Run four release cases plus four instrumented edge cases")
    parser.add_argument("--fresh", action="store_true",
                        help="Restart only the selected enrolled simulator pair before a new expanded batch")
    parser.add_argument("--scenario", choices=["A", "B", "both"])
    parser.add_argument("--variant", choices=["standard", "instrumented", "both"])
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--retries", type=int, default=0, choices=range(4))
    parser.add_argument("--no-windows", action="store_true",
                        help="Skip Device Hub window presentation while retaining all simulator UI actions")
    parser.add_argument("--resume", type=Path, help="Private interrupted batch directory")
    args = parser.parse_args()
    if args.fresh and (not args.expanded or args.resume):
        parser.error("--fresh applies only to a new --expanded batch")
    if args.expanded and (args.repeat != 1 or args.scenario or args.variant):
        parser.error("--expanded selects exactly eight trials and cannot be combined with scenario or variant selection")
    args.scenario = args.scenario or "both"
    args.variant = args.variant or ("both" if args.expanded else "standard")
    os.umask(0o077)
    folder = args.resume or Path(tempfile.mkdtemp(prefix="sc-trials.", dir="/private/tmp"))
    if folder.resolve().parent != Path("/private/tmp") or folder.is_symlink() or folder.stat().st_uid != os.getuid() or folder.stat().st_mode & 0o077:
        raise ValueError("Use an owner-only batch directory in /private/tmp")
    options = dict(seed=args.seed, repeat=args.repeat, variant=args.variant, scenario=args.scenario,
                   planVersion=PLAN_VERSION, readerVersion=READER_VERSION)
    if args.expanded:
        options["expanded"] = True
    # Old plans always presented the pair. Never mix presentation modes on resume.
    if args.no_windows:
        options["windows"] = False
    spec = folder / "plan.json"
    if args.resume:
        if json.loads(spec.read_text()) != options:
            raise ValueError("Batch parameters changed")
    else:
        if args.fresh:
            prepare_fresh_pair()
            (folder / "fresh-boot").touch(exist_ok=False)
        spec.write_text(json.dumps(options))
    print("Batch", folder, flush=True)
    rng = random.Random(args.seed)
    trials = {}
    images = {}
    for index in range(args.repeat):
        order = [(s, v) for s in ("AB" if args.scenario == "both" else args.scenario)
                 for v in (["instrumented", "standard"] if args.variant == "both" else [args.variant])]
        rng.shuffle(order)
        if args.expanded:
            # Exercise the new paths first, then run the unchanged seeded release block.
            order = EXTRA + order
        for scenario, variant in order:
            done = folder / f"{index}-{scenario}-{variant}.json"
            if done.exists():
                trial = json.loads(done.read_text())
                revalidate([trial], expanded=args.expanded)
            else:
                trial = execute_trial(folder, scenario, variant, index, args.repeat, args.retries,
                                      show_windows=not args.no_windows, expanded=args.expanded)
                with done.open("x") as f:
                    json.dump(trial, f)
            if trial["variant"] != variant or trial["scenario"] != scenario or trial["run"] in trials:
                raise RuntimeError("Unexpected trial identity")
            if images.setdefault(variant, trial["image"]) != trial["image"]:
                raise RuntimeError("App image changed during the batch")
            trials[trial["run"]] = trial
            print(f"Verified {len(trials)} · test {trial['test']:04d} · {scenario} {variant}", flush=True)
    # A failed safety check must stop the comparison, never trigger a retry
    # that would replace a valid but concerning measurement.
    print(revalidate(list(trials.values()), expanded=args.expanded), flush=True)


if __name__ == "__main__":
    main()
