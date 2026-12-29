import Foundation

/// One read or check-in at a time. The driver owns the actual session and
/// sends a fresh request for each decision. No secrets enter this schedule.
nonisolated struct AudioCheck: Equatable, Sendable {
    let number: UInt64
    let epoch: UInt64
    let started: ContinuousClock.Instant
    let deadline: ContinuousClock.Instant
    let renew: Bool
    enum DispatchError: Error { case superseded }

    /// Validate an immutable reply before handing it to the ordered loop.
    /// A denial must silence the gate even if a statistics call is blocked.
    @discardableResult
    func validate(_ response: V3Transport.Observation, binding: CallBinding) throws -> ContinuousClock.Instant {
        guard case .view(let view) = response.reply, view.descriptor == binding.descriptor,
              view.acceptedSlots == [1, 2], view.state.roomAccess, !view.state.ended,
              view.state.audioSessionCurrent == true, view.state.recoveryID == nil,
              view.state.missingAudio?.isEmpty != false, view.state.participantRemovalPending != true,
              response.version != nil, response.started >= started,
              let listening = view.audioPresenceReady, let remaining = view.state.audioLeaseRemainingMs,
              view.state.audioLeaseRenewed == (listening && renew) else { throw V3Error.invalid }
        return response.started + .milliseconds(remaining)
    }
}

nonisolated struct AudioMonitor {
    typealias Instant = ContinuousClock.Instant
    enum Lane: Hashable { case observation, relay }
    private let start: Instant
    private var due: Instant
    private var retryAfter: Instant
    private var number: UInt64 = 0
    private var epoch: UInt64 = 0
    private var failures = 0
    private var waiting = Set<Lane>()
    private var pending: AudioCheck?
    private var pendingCeiling: Instant?
    private var applying: (check: AudioCheck, started: Instant, limit: Instant)?
    private var issued = AudioDecision.release.rawValue
    private var lastConfirmation: Instant?
    private var proof: InitialAudioSample.Proof?
    private(set) var stale = false
    private(set) var rotations = 0
    private(set) var renewals: UInt64 = 0
    private(set) var confirmations = 0
    private(set) var missedChecks = 0
    private(set) var restoredChecks = 0
    var established: Bool { proof != nil }
    var stall: Instant { proof.map { $0.at + .seconds(2) } ?? start + .seconds(4) }

    init(start: Instant, deadline: Instant) {
        self.start = start
        retryAfter = start
        due = min(start + .seconds(10), deadline - .seconds(12))
    }

    func recent(_ now: Instant) -> Bool {
        guard let proof else { return false }
        return proof.at <= now && now < proof.at + .seconds(1)
    }

    mutating func observe(_ sample: InitialAudioSample, now: Instant) throws {
        // Check the old bound first. A late callback cannot repair a stall.
        guard sample.generation == 1, sample.stage == .released, sample.capture, sample.systemInput,
              now >= start, now < stall else { throw V3Error.invalid }
        if let next = sample.duplexProgress {
            guard next.at >= start, next.at <= now, now < next.at + .seconds(2), sample.playout,
                  next.inserted > 0, next.sent > 0, next.sent <= sample.sent, next.inserted <= sample.inserted
            else { throw V3Error.invalid }
            if let proof {
                if next == proof { return }
                guard next.at > proof.at, next.sent > proof.sent, next.inserted > proof.inserted
                else { throw V3Error.invalid }
            }
            proof = next
        } else if established { throw V3Error.invalid }
    }

    // Once stale, an ordinary view, socket or delayed in-flight response
    // cannot restore service status. Require a newer, session-scoped read.
    mutating func invalidate(until time: Instant, lane: Lane? = nil) {
        if let lane { waiting.insert(lane) }
        epoch += 1
        stale = true
        retryAfter = max(retryAfter, time)
    }

    mutating func succeeded(_ lane: Lane) { waiting.remove(lane) }

    mutating func rotated(at now: Instant) {
        rotations += 1
        invalidate(until: now)
    }

    mutating func next(now: Instant, deadline: Instant) throws -> AudioCheck? {
        guard now < min(stall, deadline) else { throw V3Error.invalid }
        guard applying == nil else { return nil }
        if let pending {
            if pending.epoch == epoch && now >= pending.started + .seconds(1) {
                invalidate(until: now)
            }
            return nil
        }
        // Both sides receive the earlier remaining lease. If the peer
        // hasn't checked in yet, retry sooner, without a tight request loop.
        guard waiting.isEmpty, now >= retryAfter, recent(now), let proof else { return nil }
        if !stale {
            due = min(due, deadline - .seconds(12))
            guard proof.at >= max(due, retryAfter),
                  lastConfirmation.map({ proof.at > $0 }) ?? true else { return nil }
        }
        number += 1
        let request = AudioCheck(number: number, epoch: epoch, started: now, deadline: deadline, renew: !stale)
        pendingCeiling = nil
        pending = request
        return request
    }

    // A task can be descheduled between reserving a read and dispatching it.
    // An expired proof or an intervening outage requires a fresh read first.
    mutating func dispatch(_ request: AudioCheck, now: Instant, deadline: Instant) throws -> Bool {
        guard pending == request, now >= request.started, now < min(deadline, request.deadline, stall)
        else { throw V3Error.invalid }
        guard request.epoch == epoch, waiting.isEmpty, request.renew == !stale,
              now < request.started + .seconds(1), recent(now) else {
            pending = nil
            invalidate(until: now)
            return false
        }
        return true
    }

    mutating func consume(_ request: AudioCheck, now: Instant) throws -> Bool {
        guard pending == request, now >= request.started, now < stall else { throw V3Error.invalid }
        pending = nil
        return request.epoch == epoch && now < request.started + .seconds(1) && recent(now)
    }

    mutating func retry(_ error: Error, now: Instant, deadline: Instant) throws {
        guard let next = Self.retryTime(error, attempt: failures, now: now, deadline: deadline)
        else { throw error }
        failures += 1
        missedChecks += 1
        invalidate(until: next)
    }

    // Keep the old timer while the protected actor samples the same stream
    // again. An authoritative service reply alone cannot move that timer.
    mutating func propose(_ request: AudioCheck, started: Instant, limit offered: Instant)
        throws -> (revision: UInt64, deadline: Instant) {
        let limit = min(offered, pendingCeiling ?? offered)
        guard request.renew, request.epoch == epoch, !stale, applying == nil, pending == nil,
              limit > started, issued < .max else { throw V3Error.invalid }
        issued += 1
        applying = (request, started, limit)
        pendingCeiling = nil
        return (issued, limit)
    }

    mutating func restrictProposal(to limit: Instant) -> Bool {
        // A concurrent ordinary read can finish before the renewal response.
        // Carry its ceiling into the grant even when the old lease is shorter.
        if pending?.renew == true {
            if let pendingCeiling, pendingCeiling <= limit { return false }
            pendingCeiling = limit
            return true
        }
        guard let applying, limit < applying.limit else { return false }
        self.applying = (applying.check, applying.started, limit)
        return true
    }

    mutating func applied(at now: Instant) throws -> Instant? {
        guard let applying, now < applying.limit, now < applying.started + .seconds(1),
              recent(now), let proof, proof.at >= applying.started else { throw V3Error.invalid }
        self.applying = nil
        guard applying.check.epoch == epoch && !stale else { return nil }
        confirmed(applying.check, now: now, deadline: applying.limit)
        return applying.limit
    }

    mutating func confirmed(_ request: AudioCheck, now: Instant, deadline: Instant) {
        if !request.renew && failures > 0 { restoredChecks += 1 }
        stale = false
        lastConfirmation = now
        failures = 0
        confirmations += 1
        if request.renew {
            renewals += 1
            due = min(now + .seconds(10), deadline - .seconds(12))
            retryAfter = now + .seconds(1)
        }
    }

    static func retryFloor(_ error: Error) -> Duration? {
        switch error {
        case V3Error.response(let status, let seconds) where [429, 500, 502, 503, 504].contains(status):
            return .seconds(Int64(seconds ?? 0))
        case let url as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(url.code):
            return .zero
        default: return nil
        }
    }

    static func retryTime(_ error: Error, attempt: Int, now: Instant, deadline: Instant) -> Instant? {
        guard let floor = retryFloor(error) else { return nil }
        // A retry falling outside the lease is never sent. Existing
        // authenticated media may continue only up to that same deadline.
        guard (0..<4).contains(attempt) else { return deadline }
        let backoff = max(floor, .milliseconds(250 << attempt))
        return OrderedRelay.jittered(backoff, now: now, limit: deadline).map { now + $0 } ?? deadline
    }
}
