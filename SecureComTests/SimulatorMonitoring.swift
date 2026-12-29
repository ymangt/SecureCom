#if targetEnvironment(simulator)
import AVFAudio
import Foundation
import SecureMedia
import XCTest
@testable import SecureCom

// Test bundle only. The package runs its manual engine with OS access denied.
// Stand in for the two system-input predicates in the model, never for a
// counter, a packet proof, a lease, a retirement or a transport operation.
@MainActor
private struct SimulatedPermission: MicrophoneAccess {
    var granted: Bool { AVAudioApplication.shared.recordPermission == .denied }
    func request() async -> Bool { XCTFail("Unexpected prompt"); return false }
}

private actor ManualOwner: HandshakeOwner {
    nonisolated let owner: CallHandshake
    nonisolated var publicKey: Data { owner.publicKey }
    private let removal: URL?
    private var matching: ContinuousClock.Instant?
    private var awaitingRemoval = false
    init(_ binding: CallBinding, _ directory: PeerDirectory, removal: URL?) throws {
        owner = try CallHandshake(binding, directory: directory, call: ProtectedAudioCall())
        self.removal = removal
    }
    func prepare(_ challenge: V3Challenge, now: UInt64) async throws -> ApprovalAuthorization.Prepared {
        try await owner.prepare(challenge, now: now)
    }
    func verify(_ records: [V3Record], submitted: Data, deadline: ContinuousClock.Instant) async throws {
        try await owner.verify(records, submitted: submitted, deadline: deadline)
    }
    func advance(_ event: HandshakeEvent) async throws -> HandshakeStep {
        // Controlled warm refusal only. Delay one inbound setup flight, then
        // let the local provider remove this participant before subscribe.
        // Nothing injects a failure into the actor or fabricates a receipt.
        if let removal {
            if let matching, case .wire = event {
                try await Task.sleep(until: matching + .milliseconds(4639), clock: .continuous)
                self.matching = nil
            }
            if awaitingRemoval {
                let limit = ContinuousClock.now + .seconds(4)
                while !FileManager.default.fileExists(atPath: removal.path) {
                    guard ContinuousClock.now < limit else { throw V3Error.invalid }
                    try await Task.sleep(for: .milliseconds(10))
                }
                awaitingRemoval = false
            }
        }
        let result = try await owner.advance(event)
        guard case .audio(let actual) = result.stage else { return result }
        guard !actual.systemInput else { owner.revoke(); throw V3Error.invalid }
        if removal != nil {
            if actual.stage == .matching && matching == nil { matching = .now }
            if actual.stage == .binding { awaitingRemoval = true }
        }
        if actual.stage != .released { return result }
        let sample = InitialAudioSample(stage: actual.stage, generation: actual.generation, sealed: actual.sealed,
            sent: actual.sent, probes: actual.probes, received: actual.received, inserted: actual.inserted,
            capture: actual.capture, systemInput: actual.capture, playout: actual.playout,
            duplexProgress: actual.duplexProgress)
        return HandshakeStep(stage: .audio(sample), outbound: result.outbound)
    }
    nonisolated func revoke() { owner.revoke() }
    nonisolated func shortenLease(to deadline: ContinuousClock.Instant) { owner.shortenLease(to: deadline) }
    func close() async -> Bool { await owner.close() }
    func retirement() async -> AudioRetirement? { await owner.retirement() }
}

extension SimulatorMicrophoneTests {
    /// Drive the real service and packaged media actor without a device
    /// input. A separate foreground observer owns this disposable test model.
    func exerciseMonitoring(_ name: String, role: Person, initiator: Person, enrollment: Enrollment, folder: URL,
                            origin: ContinuousClock.Instant, peer: (String) -> Bool,
                            record: (String, [String: Any]) throws -> Void) async throws {
        enum Failure: Error { case setup, progress, timeout, closure }
        guard let seconds = ["minute": 60, "faults": 300, "soak": 600, "stall": 0, "expiry": 0,
                             "denial": 0, "replaced": 0, "short": 5, "refusal": 0][name],
              AVAudioApplication.shared.recordPermission == .denied else { throw Failure.setup }
        let shared = SecureComApp.sharedModel
        shared.sceneChanged(.background)
        let removal = name == "refusal" && role == initiator ? folder.appendingPathComponent("removed.json") : nil
        let model = CallModel(enrollment: enrollment, microphone: SimulatedPermission(),
                              factory: { try ManualOwner($0, $1, removal: removal) })
        guard let poll = model.pollID else { throw Failure.setup }
        let observer = Task { await model.poll(poll) }
        defer { observer.cancel() }
        let started = ContinuousClock.now
        func wait(_ until: ContinuousClock.Instant, _ done: () -> Bool) async throws {
            while !done() {
                guard ContinuousClock.now < until else { throw Failure.timeout }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await wait(started + .seconds(15)) { model.canStart }
        try record("ready", ["permission": false])
        try await wait(started + .seconds(18)) { peer("ready") }
        if role == initiator { await model.start() }
        try await wait(started + .seconds(23)) { model.canApprove }
        guard let id = model.state.callID else { throw Failure.setup }
        defer { if model.active { model.endCall(id) } }
        model.approveIntent(id)
        try await wait(started + .seconds(30)) { model.stage == .accepted && model.audioPhase == .off }
        try record("accepted", ["off": true])
        try await wait(started + .seconds(31)) { peer("accepted") }
        model.joinAudio(id)
        var first: ContinuousClock.Instant?
        var observations = 0, advances = 0, transitions = 0, staleSamples = 0
        var sent: UInt64 = 0, inserted: UInt64 = 0, received: UInt64 = 0
        var rotations = 0, renewals: UInt64 = 0
        var missed = 0, restored = 0, staleAdvances = 0
        var originalLeaseMs: Int64 = 0, firstMissMs: Int64 = 0
        func milliseconds(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Int64 {
            let elapsed = start.duration(to: end).components
            return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        }
        var proof: ContinuousClock.Instant?
        var stale = false, completed = false
        var maximumGap = Duration.zero
        var failure: Error?
        do {
            let setup = ContinuousClock.now
            var last: InitialAudioSample.Stage?
            while model.active && model.stage == .accepted {
                let now = ContinuousClock.now
                guard AVAudioApplication.shared.recordPermission == .denied,
                      now < (first.map { $0 + .seconds(max(45, seconds + 10)) } ?? setup + .seconds(12))
                else { throw Failure.timeout }
                if let sample = model.audioProgress.latest {
                    if sample.stage != last {
                        try record("stage-" + String(sample.stage.rawValue), [
                            "capture": sample.capture, "render": sample.playout, "generation": sample.generation,
                            "sent":sample.sent, "received":sample.received, "inserted":sample.inserted])
                        last = sample.stage
                    }
                    if sample.stage != .released {
                        guard !sample.capture, !sample.playout, sample.inserted == 0 else { throw Failure.progress }
                    } else if let monitor = model.monitor {
                        guard name != "refusal", model.audioProgress.confirmed != nil, sample.generation == 1, sample.capture,
                              sample.sent >= sent, sample.received >= received, sample.inserted >= inserted,
                              let deadline = model.state.audioDeadline
                        else { throw Failure.progress }
                        if now >= min(deadline, monitor.stall) {
                            // The actor and timer may be awaiting their next
                            // turn. Never supply a successful End for them.
                            guard seconds == 0, !model.audioReadyForPresentation else { throw Failure.progress }
                            try await Task.sleep(for: .milliseconds(5))
                            continue
                        }
                        observations += 1
                        if stale != model.audioServiceStale { transitions += 1; stale = model.audioServiceStale }
                        if stale {
                            staleSamples += 1
                            guard !model.audioReadyForPresentation, !model.audioEntry.permitsIntent else {
                                throw Failure.progress
                            }
                        }
                        if let next = sample.duplexProgress?.at, next != proof {
                            if let proof {
                                guard next > proof, next < proof + .seconds(2) else { throw Failure.progress }
                                maximumGap = max(maximumGap, proof.duration(to: next))
                            }
                            advances += 1
                            if stale { staleAdvances += 1 }
                            proof = next
                        }
                        rotations = monitor.rotations
                        renewals = monitor.renewals
                        if let first, missed == 0, monitor.missedChecks > 0 {
                            firstMissMs = milliseconds(first, now)
                        }
                        missed = monitor.missedChecks
                        restored = monitor.restoredChecks
                        sent = sample.sent
                        inserted = sample.inserted
                        received = sample.received
                        if first == nil && model.audioReadyForPresentation {
                            first = now
                            originalLeaseMs = milliseconds(now, deadline)
                            try record("monitored", ["sent": sent, "received": received, "inserted": inserted])
                        }
                        if let first, seconds > 0, now >= first + .seconds(seconds), !completed,
                           model.audioReadyForPresentation {
                            try record("duration", ["seconds": seconds])
                            completed = true
                        }
                        if completed && role == initiator && peer("duration") {
                            model.endCall(id)
                            break
                        }
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            failure = error
            if model.active { model.endCall(id) }
        }
        // Observe departure from the attempt before waiting for asynchronous
        // room cleanup. Provider cleanup must not inflate the stop interval.
        let stopped = ContinuousClock.now
        // Sample all three conditions together. Awaiting them in sequence
        // would charge a late service reply to a fast local stop or vice versa.
        var retired, acknowledged, cleared: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            guard now < stopped + .seconds(10) else { throw Failure.timeout }
            let local = model.stop == nil && model.audioPhase == .off && model.lastRetirement != nil
            let ended = model.state.ended && model.state.callID == id && !model.awaitingEndConfirmation
            let clean = ended && !model.closureUnconfirmed
            guard retired == nil || local, acknowledged == nil || ended, cleared == nil || clean else {
                throw Failure.closure
            }
            if local && retired == nil { retired = now }
            if ended && acknowledged == nil { acknowledged = now }
            if clean && cleared == nil { cleared = now }
            if let retired, let acknowledged, let cleared {
                // Write only after all three have settled. No I/O on the stop path.
                try record("shutdown", ["monitorMs": first.map { milliseconds(origin, $0) } ?? 0,
                                        "departedMs": milliseconds(origin, stopped),
                                        "retiredMs": milliseconds(origin, retired),
                                        "acknowledgedMs": milliseconds(origin, acknowledged),
                                        "clearedMs": milliseconds(origin, cleared)])
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let end = model.lastRetirement, let reason = model.state.termination?.reason,
              model.monitor == nil, !model.audioReadyForPresentation else { throw Failure.closure }
        try record("closed", ["off": true, "reason": reason.rawValue, "checkpoint": end.checkpoint,
                              "outcome": end.outcome, "generation": end.generation, "released": end.released,
                              "sealed": end.sealed, "sent": end.sent, "received": end.received, "inserted": end.inserted])
        let interval = maximumGap.components
        try record("observations", ["samples": observations, "advances": advances, "transitions": transitions,
                                    "stale": staleSamples, "rotations": rotations, "renewals": renewals,
                                    "missed": missed, "restored": restored, "staleAdvances": staleAdvances,
                                    "firstMissMs": firstMissMs, "originalLeaseMs": originalLeaseMs,
                                    "elapsedMs": first.map { milliseconds($0, stopped) } ?? 0,
                                    "proofAgeMs": proof.map { milliseconds($0, stopped) } ?? 0,
                                    "maximumGapUs": interval.seconds * 1_000_000 + interval.attoseconds / 1_000_000_000_000,
                                    "sent": sent, "received": received, "inserted": inserted, "manual": true])
        if let failure { throw failure }
        if name == "refusal" {
            guard first == nil, sent == 0, !end.released, end.generation == 1, end.sealed == 0,
                  end.received == 0, end.inserted == 0 else { throw Failure.progress }
            return
        }
        guard first != nil, seconds == 0 || completed, end.released, end.generation == 1,
              end.sent >= sent, end.received >= received, end.inserted >= inserted,
              AVAudioApplication.shared.recordPermission == .denied else { throw Failure.progress }
    }
}
#endif
