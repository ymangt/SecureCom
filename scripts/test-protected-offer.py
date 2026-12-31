"""Test ordering of publisher offers, actual publication and initial
transport readiness.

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


TRANSPORTS = [f"{side}-{value}" for side in ("publisher", "subscriber")
              for value in ("new", "connecting", "pending", "failed")]


def schedule_transport(core):
    # Exercise the first connection check, independently of sender SSRC.
    # Only hold back the report of an already connected test transport.
    # Do not change either real RTC connection or subsequent validation.
    room = core/"Room.swift"
    anchor = "    @RTC private func initialPairReady() throws -> Bool {"
    change(room, anchor, """
    @RTC private static var observedInitial: UInt64?
    @RTC private func fixtureState(_ actual: LKRTCPeerConnectionState, side: String) throws -> LKRTCPeerConnectionState {
        let args = CommandLine.arguments
        guard args[1] != args[2], actual == .connected else { return actual }
        let folder = URL(fileURLWithPath: args[0]).deletingLastPathComponent()
        let action = try String(contentsOf: folder.appendingPathComponent("schedule"), encoding: .utf8)
        guard action.hasPrefix(side + "-") else { return actual }
        let now = DispatchTime.now().uptimeNanoseconds
        if Self.observedInitial == nil {
            Self.observedInitial = now
            try Data((args[1] + " " + action).utf8)
                .write(to: folder.appendingPathComponent("offer.receipt"), options: .withoutOverwriting)
        }
        guard let start = Self.observedInitial else { throw LiveKitError(.invalidState) }
        let elapsed = (now - start) / 1000
        if action.hasSuffix("-failed") {
            if elapsed == 0 { return .failed }
            // A second attempt after a failure must fail the test.
            try Data("repeated".utf8).write(to:folder.appendingPathComponent("identifier.receipt"))
            return .failed
        }
        let pending = action.hasSuffix("-pending")
        if elapsed >= (pending ? 4_500_000 : 350_000) {
            let receipt = folder.appendingPathComponent("identifier.receipt")
            if !FileManager.default.fileExists(atPath: receipt.path) {
                try Data(String(elapsed).utf8).write(to:receipt, options:.withoutOverwriting)
            }
            if !pending { return actual }
        }
        return action.hasSuffix("-new") ? .new : .connecting
    }
""" + anchor)
    for name, side in (("sender", "publisher"), ("receiver", "subscriber")):
        change(room, f"        let {name} = pair.{side}.connectionState",
               f'        let {name} = try fixtureState(pair.{side}.connectionState, side:"{side}")')


def schedule_publication(core):
    participant = core.parent/"Participant/LocalParticipant.swift"
    change(participant, """        let result = try await _publishSerialRunner.run {
            try await self._publish(track: audioTrack, options: options)
        }
        guard let result else { throw LiveKitError(.invalidState) }
        return result""", """
        let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let plan = try String(contentsOf: directory.appendingPathComponent("schedule"), encoding: .utf8)
            .split(separator: "-")
        guard plan.count == 3, let duration = Int(plan[2]) else { throw LiveKitError(.invalidState) }
        let role = CommandLine.arguments[1]
        func delay(_ point: String) async throws {
            guard role == plan[0], point == plan[1] else { return }
            let began = DispatchTime.now().uptimeNanoseconds
            try await Task.sleep(nanoseconds: UInt64(duration) * 1_000_000)
            let us = (DispatchTime.now().uptimeNanoseconds - began) / 1000
            try Data((role + " " + point + " " + String(us)).utf8)
                .write(to: directory.appendingPathComponent("offer.receipt"), options: .withoutOverwriting)
        }
        try await delay("before")
        let result = try await _publishSerialRunner.run {
            try await self._publish(track: audioTrack, options: options)
        }
        guard let result else { throw LiveKitError(.invalidState) }
        try await delay("after")
        return result""")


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
    if action in ("delayed", "pending", "withheld"):
        verify(log, initiator, first, action)
        print("Offer", action, "publisher", responder, "first approval", first, "passed", flush=True)
    elif action in TRANSPORTS:
        verify_transport(log, initiator, first, action)
        print("Transport", action, "responder", responder, "first approval", first, "passed", flush=True)
    else:
        verify_publication(log, initiator, first, action)
        print("Publication", action, "initiator", initiator, "first approval", first, "passed", flush=True)


def verify_transport(log, initiator, first, action):
    if (initiator not in ("1", "2") or first not in ("1", "2") or action not in TRANSPORTS or
            log.name != f"{initiator}{first}-{action}.log"):
        raise SystemExit("Unexpected initial transport case")
    responder = "2" if initiator == "1" else "1"
    delayed = action.endswith(("-connecting", "-new"))
    failed = action.endswith("-failed")
    for suffix in (".log", ".control", ".schedule", ".exit", ".identifier", ".retirement"):
        item = log.with_suffix(suffix)
        absent = suffix == ".retirement" or (failed and suffix == ".identifier")
        if item.is_symlink() or (item.exists() if absent else not item.is_file()):
            raise SystemExit("Unexpected initial transport evidence")
    if (log.with_suffix(".schedule").read_text() != action or
            log.with_suffix(".control").read_text() != responder+" "+action or
            log.with_suffix(".exit").read_text() != ("0\n" if delayed else "1\n")):
        raise SystemExit("Unexpected initial transport result")
    if not failed:
        elapsed = log.with_suffix(".identifier").read_text()
        lower = 350_000 if delayed else 4_500_000
        if not elapsed.isdecimal() or not lower <= int(elapsed) < 6_000_000:
            raise SystemExit("Unexpected initial transport duration")
    verify_phases(log, initiator, first, "delayed" if delayed else "failed" if failed else "pending",
                  lambda suffix, value: value is None and not log.with_suffix(suffix).exists(),
                  refusal_stage="initialTransport")


def verify_publication(log, initiator, first, action):
    slot, point, ms = action.split("-")
    if (not all(s in ("1", "2") for s in (slot, initiator, first)) or
            point not in ("before", "after") or ms not in ("125", "4639") or
            log.name != f"{initiator}{first}-{action}.log"):
        raise SystemExit("Unexpected publication case")
    for path in (log, log.with_suffix(".control"), log.with_suffix(".schedule"), log.with_suffix(".exit")):
        if path.is_symlink() or not path.is_file():
            raise SystemExit("Missing publication evidence")
    fields = log.with_suffix(".control").read_text().split()
    if (len(fields) != 3 or fields[:2] != [slot, point] or not fields[2].isdecimal()
            or int(fields[2]) < int(ms)*1000 or log.with_suffix(".schedule").read_text() != action
            or log.with_suffix(".exit").read_text() != "0\n"
            or any(log.with_suffix(ext).exists() or log.with_suffix(ext).is_symlink()
                   for ext in (".identifier", ".retirement"))):
        raise SystemExit("Publication did not complete as scheduled")
    verify_phases(log, initiator, first, "delayed", None, refusal_stage=None)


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
    verify_phases(log, initiator, first, action, matches, refusal_stage="senderSource")


def verify_phases(log, initiator, first, action, matches, *, refusal_stage):
    error = "Unexpected publisher order result in "+str(log)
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
        elif line.startswith(("Error:", "retirement ", "termination ", "trials ", "startup ")):
            outcomes.append(line)

    if action == "delayed":
        ok = ((matches is None or matches(".retirement", None)) and
              outcomes == ["termination close peerControlAndAlert", f"trials 1 {initiator} {first}"] and
              lines[-2:] == outcomes)
    else:
        # The client emits refusal only after confirming shutdown. Native
        # causes are stopped (1) after timeout and binding (4) after removal.
        reason = "participants" if action == "withheld" else None
        cause = "4" if action == "withheld" else "1"
        responder = "2" if initiator == "1" else "1"
        ok = matches(".retirement", reason) and outcomes == [
            "retirement cause "+cause, f"startup checkpoint {responder} {refusal_stage}", "Error: refusal"]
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
            expected.append({"pending":"wire refused-timeout", "withheld":"wire refused-media",
                             "failed":"wire refused-attachment"}[action])
        if steps != expected:
            raise SystemExit(error)
    if not ok:
        raise SystemExit(error)


def main(work, device, mode):
    os.umask(0o077)
    verifier = ROOT/"scripts/verify-protected-release.py"
    run([sys.executable, "-B", verifier, work], cwd=ROOT, check=True)
    dest = Path(mkdtemp(prefix=mode+".", dir=work))
    print(dest, flush=True)
    (dest/"sdk").mkdir()
    run(["cp", "-cR", work/"sdk/Vendor", dest/"sdk"], check=True)
    for name in ("crypto", "tls", "rtc", "peer-checks", "protected-client"):
        run(["cp", "-cR", work/name, dest], check=True)
    core = dest/"sdk/Vendor/client-sdk-swift/Sources/LiveKit/Core"
    {"offer": schedule, "publication": schedule_publication, "transport": schedule_transport}[mode](core)
    run(["bash", "scripts/build-protected-probes.sh", dest], cwd=ROOT, check=True)
    run([sys.executable, "-B", verifier, "--audio-only", dest/"sdk-probe-client",
         dest/"protected-client"], cwd=ROOT, check=True)
    actions = ([f"{slot}-{edge}-{ms}" for slot in ("1", "2") for edge in ("before", "after")
                for ms in (125, 4639)] if mode == "publication" else
               TRANSPORTS if mode == "transport" else ("delayed", "pending", "withheld"))
    for initiator in ("1", "2"):
        for first in ("1", "2"):
            for action in actions:
                check(dest, device, initiator, first, action)


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4) or sys.argv[3:] not in ([], ["--publication"], ["--transport"]):
        raise SystemExit("Expected private build, disposable simulator UUID and optional --publication or --transport")
    main(Path(sys.argv[1]).resolve(strict=True), str(UUID(sys.argv[2])).upper(),
         sys.argv[3][2:] if sys.argv[3:] else "offer")
