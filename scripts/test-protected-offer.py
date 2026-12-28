"""Schedule a publisher offer after the receiver becomes available.

Only a disposable copy of the synthetic simulator SDK gets the scheduling
control. The call actor, native gate and media client are the ordinary sources.
"""
import os
from pathlib import Path
from subprocess import run, STDOUT
import sys
from tempfile import mkdtemp
from uuid import UUID

ROOT = Path(__file__).resolve().parents[1]


def change(path, before, after):
    if path.resolve(strict=True) != path:
        raise SystemExit("Expected a private copy of "+path.name)
    contents = path.read_text()
    if contents.count(before) != 1:
        raise SystemExit("Unexpected test SDK source in "+path.name)
    path.write_text(contents.replace(before, after))


def schedule(core):
    # The RTC executor serializes the two observations. Neither endpoint can
    # advance by sleeping for long enough. Delay the responder, which is
    # the first endpoint driven through subscribe by the ordered relay.
    change(core/"Transport.swift", "    func negotiate(force: Bool = false) async throws {", """
    static var fixtureSawPendingSender = false
    static var fixtureKeepPending = false
    static var fixtureObservedOffer = false

    private func fixtureHoldIdentifier() {
        Self.fixtureKeepPending = true
    }

    private func fixtureWaitForSender() async throws {
        let until = DispatchTime.now() + .seconds(5)
        while !Self.fixtureSawPendingSender {
            guard DispatchTime.now() < until else { throw LiveKitError(.invalidState) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func negotiate(force: Bool = false) async throws {""")
    change(core/"Transport.swift", """            await _debounce.schedule {
                try await self.createAndSendOffer()""", """            await _debounce.schedule {
                if CommandLine.arguments[1] != CommandLine.arguments[2] {
                    try await self.fixtureWaitForSender()
                    let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                    let action = try String(contentsOf: folder.appendingPathComponent("schedule"), encoding: .utf8)
                    let receipt = folder.appendingPathComponent("offer.receipt")
                    try Data((CommandLine.arguments[1] + " " + action).utf8)
                        .write(to: receipt, options: .withoutOverwriting)
                    if action == "withheld" { return }
                    if action == "pending" {
                        await self.fixtureHoldIdentifier()
                    } else if action != "delayed" {
                        throw LiveKitError(.invalidState)
                    }
                }
                try await self.createAndSendOffer()""")
    change(core/"Room.swift", "                guard let ssrc = encoding.ssrc else { return false }", """
                if CommandLine.arguments[1] != CommandLine.arguments[2] {
                    if encoding.ssrc == nil { Transport.fixtureSawPendingSender = true }
                    guard Transport.fixtureSawPendingSender else { throw LiveKitError(.invalidState) }
                    if Transport.fixtureKeepPending, encoding.ssrc != nil {
                        if !Transport.fixtureObservedOffer {
                            let path = URL(fileURLWithPath: CommandLine.arguments[0])
                                .deletingLastPathComponent().appendingPathComponent("identifier.receipt")
                            try Data("pending".utf8).write(to: path, options: .withoutOverwriting)
                            Transport.fixtureObservedOffer = true
                        }
                        return false
                    }
                }
                guard let ssrc = encoding.ssrc else { return false }""")
    change(core/"Room.swift", "        protectedStop.read { $0 }?()", """        let watched = protectedRetirement.read { $0.attached } && protectedStop.read({ $0 }) != nil
        protectedStop.read { $0 }?()
        if watched, CommandLine.arguments[1] != CommandLine.arguments[2],
           let kind = protectedCause.read({ $0 }) {
            let path = URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent().appendingPathComponent("retirement.receipt")
            try? Data(kind.utf8).write(to: path, options: .withoutOverwriting)
        }""")


def check(dest, device, initiator, first, action):
    env = {k:v for k,v in os.environ.items() if not k.startswith("SC_")}
    env.update(SC_TEST_SUITE="0002", SC_FIRST=first, SC_INITIATOR=initiator,
               SC_TRACE="1", SC_SDK_PROBES="1", SC_TLS_ARCHIVES=str(dest/"tls"),
               SC_PEER_BIN=str(dest/"peer-checks"))
    responder = "2" if initiator == "1" else "1"
    log = dest/(initiator+first+"-"+action+".log")
    if any(dest.glob("*.receipt")):
        raise SystemExit("Stale publisher receipt")
    with (dest/"schedule").open("x") as control:
        control.write(action)
    with log.open("xb") as stream:
        result = run(["bash", "scripts/node.sh", "ProtectedMediaHarness/Integrated/rooms.mjs",
                      dest, device, "close"], cwd=ROOT, env=env, stdout=stream, stderr=STDOUT)
    (dest/"schedule").rename(log.with_suffix(".schedule"))
    with log.with_suffix(".exit").open("x") as status:
        status.write(str(result.returncode)+"\n")
    for name, suffix in (("offer", ".control"), ("identifier", ".identifier"), ("retirement", ".retirement")):
        path = dest/(name+".receipt")
        if path.is_symlink():
            raise SystemExit("Unexpected publisher receipt")
        if path.is_file():
            path.rename(log.with_suffix(suffix))
    verify(log, initiator, first, action)
    print("Offer", action, "publisher", responder, "first approval", first, "passed", flush=True)


def verify(log, initiator, first, action):
    """Recheck a single local run without a simulator. Keep the original exit status."""
    if (initiator not in ("1", "2") or first not in ("1", "2") or
            action not in ("delayed", "pending", "withheld") or
            log.name != f"{initiator}{first}-{action}.log"):
        raise SystemExit("Unexpected publisher test case")
    responder = "2" if initiator == "1" else "1"

    def matches(suffix, expected):
        path = log.with_suffix(suffix)
        if path.is_symlink():
            return False
        if expected is None:
            return not path.exists()
        return path.is_file() and path.read_bytes() == expected.encode()

    if not matches(".schedule", action) or not matches(".control", responder+" "+action):
        raise SystemExit("Missing publisher scheduling control for "+str(log))
    if not matches(".identifier", "pending" if action == "pending" else None):
        raise SystemExit("Missing pending sender control for "+str(log))
    error = "Unexpected publisher order result in "+str(log)
    if log.is_symlink() or not log.is_file() or not matches(".exit", "0\n" if action == "delayed" else "1\n"):
        raise SystemExit(error)

    # The two clients can interleave. Check each client's observed barriers
    # separately, including the command that admitted input or stopped it.
    lines = log.read_text().splitlines()
    phases = {"1": [], "2": []}
    outcomes = []
    # rooms.mjs waits for both endpoints at each of these three barriers.
    required = {"grant": "accepted", "activate": "refreshing", "release": "confirmed"}
    reached = {"1": set(), "2": set()}
    for line in lines:
        if line.startswith("phase "):
            fields = line.split()
            if len(fields) != 4 or fields[1] not in phases or outcomes:
                raise SystemExit(error)
            _, slot, command, state = fields
            if command in required and not all(required[command] in seen for seen in reached.values()):
                raise SystemExit(error)
            reached[slot].add(state)
            phases[slot].append(command+" "+state)
        elif line.startswith(("Error:", "retirement ", "termination ", "trials ")):
            outcomes.append(line)

    if action == "delayed":
        ok = (matches(".retirement", None) and
              outcomes == ["termination close peerControlAndAlert", f"trials 1 {initiator} {first}"] and
              lines[-2:] == outcomes)
    else:
        # The client emits refusal only after confirming shutdown. Native
        # causes are stopped (1) after timeout and binding (4) after removal.
        reason = "participants" if action == "withheld" else None
        cause = "1" if action == "pending" else "4"
        ok = matches(".retirement", reason) and outcomes == ["retirement cause "+cause, "Error: refusal"]
    for slot, steps in phases.items():
        caller = slot == initiator
        expected = ["start handshake", "wire confirming" if caller else "wire accepting",
                    "wire accepted", "grant matching", "wire binding" if caller else "wire tracking"]
        if action == "delayed":
            if not caller:
                expected.append("wire arming")
            expected.append("wire probes")
            # The peer READY may arrive before, during or after the local
            # readiness check. Only a phase change produces a trace entry.
            if "poll ready" in steps:
                expected.extend(["poll ready", "wire refreshing"])
            else:
                expected.append("poll refreshing" if "poll refreshing" in steps else "wire refreshing")
            expected.extend(["activate activating", "wire receipt", "wire confirmed", "release released",
                             "pause pausing", "wire parking", "wire parked",
                             "finish closed" if caller else "wire closed"])
        elif not caller:
            expected.append("wire refused-timeout" if action == "pending" else "wire refused-media")
        if steps != expected:
            raise SystemExit(error)
    if not ok:
        raise SystemExit(error)


def main(work, device):
    os.umask(0o077)
    verifier = ROOT/"scripts/verify-protected-release.py"
    run([sys.executable, "-B", verifier, work], cwd=ROOT, check=True)
    dest = Path(mkdtemp(prefix="offer.", dir=work))
    print(dest, flush=True)
    (dest/"sdk").mkdir()
    run(["cp", "-cR", work/"sdk/Vendor", dest/"sdk"], check=True)
    for name in ("crypto", "tls", "rtc", "peer-checks", "protected-client"):
        run(["cp", "-cR", work/name, dest], check=True)
    schedule(dest/"sdk/Vendor/client-sdk-swift/Sources/LiveKit/Core")
    run(["bash", "scripts/build-protected-probes.sh", dest], cwd=ROOT, check=True)
    run([sys.executable, "-B", verifier, "--audio-only", dest/"sdk-probe-client",
         dest/"protected-client"], cwd=ROOT, check=True)
    for initiator in ("1", "2"):
        for first in ("1", "2"):
            for action in ("delayed", "pending", "withheld"):
                check(dest, device, initiator, first, action)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Expected a private build and disposable simulator UUID")
    main(Path(sys.argv[1]).resolve(strict=True), str(UUID(sys.argv[2])).upper())
