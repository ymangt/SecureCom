import Foundation
import Synchronization

nonisolated protocol CallService: Sendable {
    func send(_ route: V3Request) async throws -> V3Transport.Observation
    func checkIn(_ route: V3Request, admit: @escaping @MainActor @Sendable () throws -> Void)
        async throws -> V3Transport.Observation
    func wait(_ watch: V3Transport.Watch) async throws
}

extension V3Transport: CallService {}

nonisolated enum AttemptPermission: Sendable {
    case suspended
    case active(lease: ContinuousClock.Instant?)
}

nonisolated enum AttemptProgress: Sendable {
    case submitting, uncertain, denied, approved, verifying(Bool), securing, confirming, accepted, handshakeFailed
}

/// The app owns this actor for exactly one approval intent. Service reads
/// and writes may overlap, but this actor has just one event consumer.
/// A synchronous stop does not have to enter either actor's executor.
actor CallAttemptDriver {
    typealias Factory = @Sendable (CallBinding, PeerDirectory) async throws -> any HandshakeOwner
    nonisolated let binding: CallBinding
    private let service: any CallService
    private let makeOwner: Factory
    private weak var model: CallModel?

    private struct Admission: Sendable {
        var revoked = false
        var owner: (any HandshakeOwner)?
    }
    private let admission = Mutex(Admission())
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let join = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var claimed = false
    private var mediaRequested = false
    private var creating = false
    private var creationDone = [CheckedContinuation<Void, Never>]()
    private var closing: Task<Bool, Never>?
    private(set) var retirement: AudioRetirement?
    private var submitted: ApprovalAuthorization.Submission?
    private var receipt: V3Record?

    init(binding: CallBinding, service: any CallService, model: CallModel,
         factory: @escaping Factory) {
        self.binding = binding
        self.service = service
        self.model = model
        makeOwner = factory
    }

    nonisolated func stateChanged() { updates.continuation.yield() }

    nonisolated func shortenLease(to deadline: ContinuousClock.Instant) {
        admission.withLock { $0.owner }?.shortenLease(to: deadline)
    }

    nonisolated func joinAudio() {
        join.continuation.yield()
        join.continuation.finish()
    }

    nonisolated func revoke() {
        let owner = admission.withLock { state -> (any HandshakeOwner)? in
            if state.revoked { return nil }
            state.revoked = true
            return state.owner
        }
        owner?.revoke()
        join.continuation.finish()
        updates.continuation.finish()
    }

    private nonisolated func check() throws {
        try Task.checkCancellation()
        if admission.withLock({ $0.revoked }) { throw CancellationError() }
    }

    /// Close waits even for a factory that ignores cancellation. A failed
    /// close quarantines its owner here, with no way back into run().
    func close() async -> Bool {
        revoke()
        submitted = nil
        receipt = nil
        if creating { await withCheckedContinuation { creationDone.append($0) } }
        if let closing { return await closing.value }
        guard let owner = admission.withLock({ $0.owner }) else { return true }
        let task = Task { await owner.close() }
        closing = task
        let stopped = await task.value
        if stopped {
            retirement = await owner.retirement()
            admission.withLock { $0.owner = nil }
        }
        closing = nil
        return stopped
    }

    private func create(_ directory: PeerDirectory) async throws -> any HandshakeOwner {
        try check()
        creating = true
        defer {
            creating = false
            let waiters = creationDone
            creationDone.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        let owner = try await makeOwner(binding, directory)
        let revoked = admission.withLock { value in
            value.owner = owner
            return value.revoked
        }
        if revoked { owner.revoke() }
        try check()
        return owner
    }

    /// There is only one waiter. Coalescing is safe because the source of
    /// truth is reread on every wake, including after scene transitions.
    @discardableResult
    private func ready(requireBoth: Bool = false) async throws -> ContinuousClock.Instant? {
        var signals = updates.stream.makeAsyncIterator()
        while true {
            try check()
            guard let model else { throw CancellationError() }
            let permission = try await model.permission(for: self)
            try check()
            if case .active(let lease) = permission, !requireBoth || lease != nil { return lease }
            guard await signals.next() != nil else { throw CancellationError() }
        }
    }

    private func progress(_ event: AttemptProgress) async throws {
        try check()
        guard let model else { throw CancellationError() }
        try await model.progress(event, for: self)
        try check()
    }

    func waitForForeground() async throws { try await ready() }

    func run() async {
        guard !claimed else { return }
        claimed = true
        do {
            try await ready()
            guard let directory = try await model?.revalidate(self) else { throw CancellationError() }
            try await ready()
            let owner = try await create(directory)
            try await ready()
            let observation = try await service.send(.challenge(callID: binding.id, spki: owner.publicKey))
            guard case .challenge(let challenge) = observation.reply, challenge.callID == binding.id
            else { throw V3Error.invalid }
            try await ready()
            _ = try await model?.revalidate(self)
            try await ready()
            try await model?.authorize(self, challenge: challenge, owner: owner)
            try await ready(requireBoth: true)
            _ = try await model?.revalidate(self)
            try await ready(requireBoth: true)
            try await verify(owner)
            try await ready(requireBoth: true)
            try await progress(.securing)
            do {
                let opening = try await owner.advance(.start)
                try await relay(owner, opening: opening)
            } catch {
                try? await progress(.handshakeFailed)
                throw error
            }
            throw V3Error.invalid
        } catch {
            revoke()
            await model?.attemptFailed(self, error: error)
        }
    }

    /// A lost approval reply is never a reason to sign or POST twice.
    /// Only the exact locally signed envelope can be used to start TLS.
    func submit(_ signed: ApprovalAuthorization.Submission, publicKey: Data) async throws {
        try await ready()
        let challenge = signed.challenge
        guard submitted == nil, challenge.callID == binding.id,
              admission.withLock({ $0.owner?.publicKey }) == publicKey else { throw V3Error.invalid }
        submitted = signed
        try await progress(.submitting)
        let result: V3Transport.Observation?
        do {
            try check()
            result = try await service.send(.approve(callID: binding.id, challengeID: challenge.challengeID,
                                                     signature: signed.signatures.mlDsa, optional: signed.signatures.ecdsa))
        } catch {
            try check()
            switch error {
            case is URLError, V3Error.response(502, _), V3Error.response(503, _), V3Error.response(504, _):
                try await progress(.uncertain)
                result = nil
            case V3Error.response(let status, _) where [400, 401, 403, 409, 413, 429].contains(status):
                try await progress(.denied)
                throw error
            default: throw error
            }
        }
        try await ready()
        if let result {
            guard case .view(let view) = result.reply, view.descriptor == binding.descriptor
            else { throw V3Error.invalid }
            guard view.acceptedSlots.contains(binding.slot) else {
                try await progress(.denied)
                throw V3Error.invalid
            }
            try await model?.applyApproval(result, for: self)
        }
        let record = try await read(binding.slot, reconciling: result == nil)
        guard record.callID == challenge.callID, record.slot == binding.slot,
              record.challengeID == challenge.challengeID, record.issuedAt == challenge.issuedAt,
              record.expires == challenge.expires, record.nonce == challenge.nonce,
              record.spki == publicKey, record.signature == signed.signatures.mlDsa else {
            try await progress(.verifying(false))
            throw V3Error.invalid
        }
        receipt = record
        _ = try await model?.revalidate(self)
        try await ready()
        try await progress(.approved)
    }

    private func read(_ slot: UInt8, reconciling: Bool = false) async throws -> V3Record {
        let route = V3Request.approvalRecord(callID: binding.id, slot: slot)
        let limit = ContinuousClock.now + .seconds(8)
        var retry = 0
        while true {
            try await ready()
            do {
                let result = try await service.send(route)
                try await ready()
                guard case .record(let record) = result.reply, record.slot == slot, record.callID == binding.id
                else { throw V3Error.invalid }
                return record
            } catch {
                try check()
                // The original POST can still be in flight after losing its response.
                let problem: Error
                if reconciling, case V3Error.response(409, _) = error { problem = V3Error.response(503) }
                else { problem = error }
                guard let delay = OrderedRelay.delay(for: problem, retry: retry, now: .now, limit: limit)
                else { throw error }
                retry += 1
                try await Task.sleep(for: delay)
            }
        }
    }

    private func verify(_ owner: any HandshakeOwner) async throws {
        guard let receipt, let submitted else { throw V3Error.invalid }
        do {
            let other = try await read(binding.slot == 1 ? 2 : 1)
            let pair = binding.slot == 1 ? [receipt, other] : [other, receipt]
            guard let deadline = try await ready(requireBoth: true) else { throw V3Error.invalid }
            try await owner.verify(pair, submitted: submitted.envelope, deadline: deadline)
            try await ready(requireBoth: true)
            try await progress(.verifying(true))
            self.submitted = nil
            self.receipt = nil
        } catch {
            try? await progress(.verifying(false))
            throw error
        }
    }
}

extension CallAttemptDriver {
    // At most one request in each direction. A retry has the same immutable
    // route, including its bytes, sequence or acknowledgement cursor.
    private func exchange(_ route: V3Request) async throws -> V3Reply {
        var retries = OrderedRelay.Retries()
        var interruptions = 0
        while true {
            try check()
            guard let model else { throw CancellationError() }
            let state = try await model.permission(for: self)
            try check()
            if let limit = retries.retryUntil, .now >= limit { throw V3Error.relayPullPending }
            guard case .active(let deadline?) = state else {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            do {
                let response = try await service.send(route)
                try check()
                switch (route, response.reply) {
                case (.relayPull, .chunk), (.relayPush, .acceptedThrough): break
                case (.relayPull, .idle):
                    // Bound wakeups even if a service returns 'idle' immediately.
                    let earliest = response.started + .milliseconds(400)
                    if earliest > .now { try await Task.sleep(until: earliest, clock: .continuous) }
                default: throw V3Error.invalid
                }
                if interruptions > 0 { try await model.relayReached(self) }
                return response.reply
            } catch {
                try check()
                // A strictly validated pending pull has a separate, bounded
                // retry. An ordinary denial must silence even a blocked owner.
                if mediaRequested, AudioMonitor.retryFloor(error) == nil,
                   !OrderedRelay.isPending(error, route: route) {
                    await transportFailed(error)
                    throw error
                }
                if let retry = try await model.interruptedWait(self, error: error, attemptNumber: interruptions,
                                                               relay: true) {
                    if let limit = retries.retryUntil, retry >= limit { throw error }
                    interruptions += 1
                    try await Task.sleep(until: retry, clock: .continuous)
                    continue
                }
                guard let delay = retries.delay(for: error, route: route, now: .now, limit: deadline)
                else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }

    private enum RelayEvent: Sendable {
        case reply(V3Reply)
        case join, tick, superseded
        case checked(AudioCheck, V3Transport.Observation)
        case missed(AudioCheck, any Error)
    }

    private func issueToken() async throws -> V3Credentials {
        try check()
        guard let model else { throw CancellationError() }
        try await model.checkAudio(self)
        _ = try await model.revalidate(self)
        try await model.checkAudio(self)
        let peer = binding.peer
        let participant = binding.descriptor.participants[Int(binding.slot) - 1]
        let request = UUID().uuidString.lowercased()
        try check()
        // An ambiguous token response is terminal. Never issue a replacement.
        let response = try await service.send(.token(callID: binding.id, requestID: request, participant: participant))
        try check()
        try await model.checkAudio(self)
        guard case .credentials(let token) = response.reply,
              token.url == peer.profile.media, token.participant == participant,
              token.room == "securecom-" + binding.id, token.requestID == request,
              token.recoveryID == nil, (1...16384).contains(token.token.utf8.count) else { throw V3Error.invalid }
        try V3Codec.distinct(binding.id, binding.descriptor.participants[0],
                             binding.descriptor.participants[1], token.presenceID, request)
        return token
    }

    /// One listener per token. A normal rotation reopens only this wait.
    /// It never issues a token, advances the generation or extends a lease.
    private func holdPresence(_ session: String) async throws -> RelayEvent {
        do {
            guard let model else { throw CancellationError() }
            var failures = 0
            while true {
                try check()
                let start = try await model.beginPresence(self)
                try check()
                do {
                    try await service.wait(.presence(session))
                } catch {
                    try check()
                    guard AudioMonitor.retryFloor(error) != nil else { throw error }
                    guard let retry = try await model.interruptedWait(self, error: error,
                                                                     attemptNumber: failures, relay: false)
                    else { throw error }
                    failures += 1
                    try await Task.sleep(until: retry, clock: .continuous)
                    continue
                }
                try check()
                try await model.presenceRotated(self, started: start)
                failures = 0
            }
        } catch {
            if !Task.isCancelled {
                // A remote End or session replacement wakes presence and
                // the relay independently. Revoke even if advance is still
                // suspended, then reconcile the original call exactly once.
                await transportFailed(error)
            }
            throw error
        }
    }

    private func checkIn(_ request: AudioCheck, session: String) async throws -> RelayEvent {
        try check()
        do {
            guard let model else { throw CancellationError() }
            let route = V3Request.state(callID: binding.id, session: session, renew: request.renew)
            let result = try await service.checkIn(route) {
                try self.check()
                try model.dispatchAudioCheck(request, for: self)
            }
            try check()
            let bound = try request.validate(result, binding: binding)
            // Do not queue a nearer hard stop behind a suspended SDK poll.
            if bound < request.deadline { shortenLease(to: bound) }
            return .checked(request, result)
        } catch AudioCheck.DispatchError.superseded {
            return .superseded
        } catch {
            try check()
            if AudioMonitor.retryFloor(error) == nil {
                await transportFailed(error)
                throw error
            }
            return .missed(request, error)
        }
    }

    private func transportFailed(_ error: Error, duringHandshake: Bool = false) async {
        if case V3Error.response(409, _) = error {
            // End may wake the pull before the change notification.
            revoke()
            await model?.relayClosed(self)
        } else {
            if duringHandshake { try? await progress(.handshakeFailed) }
            revoke()
            await model?.attemptFailed(self, error: error)
        }
    }

    private func grant(_ decision: AudioDecision, session: String) async throws -> InitialAudioGrant {
        guard let model else { throw CancellationError() }
        var signals = updates.stream.makeAsyncIterator()
        while true {
            try await model.checkAudio(self)
            try check()
            let response = try await service.send(.state(callID: binding.id, session: session))
            try check()
            if let grant = try await model.authorizeAudio(decision, session: session, response: response, for: self) {
                try check()
                return grant
            }
            // The first side can arrive before the other presence request.
            // The existing state observer wakes us. No second /changes waiter
            // or polling loop competes with it, and each wake requires a read.
            guard decision == .begin, let version = response.version else { throw V3Error.invalid }
            while try await model.awaitingPresence(version, for: self) {
                try check()
                guard await signals.next() != nil else { throw CancellationError() }
            }
        }
    }

    private func accept(_ step: HandshakeStep, decision: AudioDecision?, queue: inout OrderedRelay) async throws {
        try check()
        switch (decision, step.stage) {
        case (.some(let decision), .audio(let sample)):
            guard let model else { throw CancellationError() }
            try await model.observeAudio(sample, decision: decision, for: self)
            try check()
        case (_, .ended), (nil, .negotiating), (nil, .confirming), (nil, .accepted): break
        default: throw V3Error.invalid
        }
        try queue.enqueue(step.outbound)
    }

    private func relay(_ owner: any HandshakeOwner, opening: HandshakeStep) async throws {
        let id = binding.id
        try await withThrowingTaskGroup(of: RelayEvent.self) { group in
            var queue = OrderedRelay()
            var reading = false, writing = false, confirmed = false, accepted = false, ticking = false
            var session: String?
            var decision: AudioDecision?
            var stage = opening.stage
            do {
                try await accept(opening, decision: nil, queue: &queue)
                while true {
                    try await ready(requireBoth: true)
                    if stage == .ended && queue.head == nil {
                        group.cancelAll()
                        return
                    }
                    if !confirmed && (stage == .confirming || stage == .accepted) {
                        try await progress(.confirming)
                        confirmed = true
                    }
                    if stage == .accepted && queue.head == nil && !accepted {
                        try await progress(.accepted)
                        accepted = true
                        let intent = join.stream
                        group.addTask {
                            var joins = intent.makeAsyncIterator()
                            guard await joins.next() != nil else { throw CancellationError() }
                            return .join
                        }
                    }
                    if !reading && stage != .ended {
                        guard queue.consumed < .max else { throw V3Error.invalid }
                        let after = queue.consumed
                        group.addTask { .reply(try await self.exchange(.relayPull(callID: id, after: after))) }
                        reading = true
                    }
                    if !writing, let chunk = queue.head {
                        group.addTask {
                            .reply(try await self.exchange(.relayPush(callID: id, seq: chunk.sequence, data: chunk.bytes)))
                        }
                        writing = true
                    }
                    // Never release while our RECEIPT is still queued. The
                    // authenticated peer reply and a new local read are both
                    // necessary, even after a successful relay write.
                    let event: HandshakeEvent
                    if case .audio(let sample) = stage, let session, queue.head == nil,
                       sample.stage == .refreshing || sample.stage == .confirmed {
                        let next: AudioDecision = sample.stage == .refreshing ? .activate : .release
                        guard (next == .activate && decision == .begin) ||
                              (next == .release && decision == .activate) else { throw V3Error.invalid }
                        let current = try await grant(next, session: session)
                        decision = next
                        event = next == .activate ? .activate(current) : .release(current)
                    } else {
                        // This is a local SDK observation, independent of the
                        // outstanding long pull. At most one tick is queued.
                        if case .audio(let sample) = stage, sample.stage == .released,
                           let session, let model, let request = try await model.nextAudioCheck(self) {
                            group.addTask { try await self.checkIn(request, session: session) }
                        }
                        if !ticking, case .audio(let sample) = stage, sample.needsPoll {
                            let interval = sample.stage == .released ? 50 : 20
                            group.addTask {
                                try await Task.sleep(for: .milliseconds(interval))
                                return .tick
                            }
                            ticking = true
                        }
                        guard let reply = try await group.next() else { throw V3Error.invalid }
                        try await ready(requireBoth: true)
                        switch reply {
                        case .superseded: continue
                        case .reply(.acceptedThrough(let sequence)):
                            try queue.acknowledge(sequence)
                            writing = false
                            continue
                        case .reply(.chunk(let sequence, let bytes)):
                            guard (1...8192).contains(bytes.count) else { throw V3Error.size }
                            try queue.consume(sequence)
                            reading = false
                            event = .wire(bytes)
                        case .reply(.idle):
                            reading = false
                            event = .poll
                        case .tick:
                            ticking = false
                            guard case .audio(let sample) = stage, sample.needsPoll else { continue }
                            event = .poll
                        case .checked(let request, let response):
                            guard let model, let session else { throw V3Error.invalid }
                            guard let grant = try await model.checkedAudio(request, session: session,
                                                                          response: response, for: self)
                            else { continue }
                            event = .renew(grant)
                        case .missed(let request, let error):
                            guard let model else { throw CancellationError() }
                            try await model.missedAudioCheck(request, error: error, for: self)
                            continue
                        case .join:
                            guard accepted, stage == .accepted, session == nil else { throw V3Error.invalid }
                            mediaRequested = true
                            let credentials = try await issueToken()
                            let presence = credentials.presenceID
                            session = presence
                            group.addTask { try await self.holdPresence(presence) }
                            let current = try await grant(.begin, session: presence)
                            decision = .begin
                            event = .begin(current, token: credentials.token)
                        default: throw V3Error.invalid
                        }
                    }
                    if decision != nil {
                        guard let model else { throw CancellationError() }
                        try await model.checkAudio(self)
                    }
                    try check()
                    let step = try await owner.advance(event)
                    let applied: AudioDecision?
                    if case .renew = event { applied = .renew } else { applied = decision }
                    try await accept(step, decision: applied, queue: &queue)
                    stage = step.stage
                }
            } catch {
                if session != nil { owner.revoke() }
                group.cancelAll()
                // A terminal transport failure has no further input. Never
                // equate EOF with a verified peer close or a new authority.
                if !admission.withLock({ $0.revoked }) {
                    if session == nil { _ = try? await owner.advance(.endOfStream) }
                    await transportFailed(error, duringHandshake: session == nil)
                }
                throw error
            }
        }
    }
}
