import Foundation
internal import CProtectedMedia

// Private synchronous state machine. Only the owning ProtectedAudioCall actor
// accesses this object, the TLS pointer, or the ordered control stream.
final class CallSecuritySession {
    typealias V = ApprovalV3
    enum Failure: String, Error { case state, expired, channel, approval, control, media, recovery, grant }
    typealias Stage = ProtectedStage
    typealias Grant = MediaGrant
    private var peer: OpaquePointer?
    private var control: MediaControl?
    private var pending = Data()
    private var deadline: ContinuousClock.Instant?
    private let limit = ContinuousClock.now.advanced(by:.seconds(7200))
    private var localSID: String?
    private var g = Data(), b = Data()
    private var last: UInt64?
    private var recovery: String?
    private var retiredIDs: Set<String> = []
    private var tokenSession: String?
    private var usedTokens: Set<String> = []
    private var revision: UInt64 = 0
    private var pauseSent = false
    private(set) var remoteSID: String?
    private(set) var stage = Stage.fresh
    private(set) var generation: UInt32 = 0
    private(set) var binding: V.Verified?
    private(set) var media: SCProtectedGate?
    private(set) var remoteClose = false
    private(set) var remoteAlert = false
    let spki: Data

    init() throws {
        guard let ptr = sc_create() else { throw Failure.channel }
        var bytes = [UInt8](repeating: 0, count: 1974)
        guard sc_public(ptr, &bytes, bytes.count) == 1 else { sc_free(ptr); throw Failure.channel }
        spki = Data(bytes)
        peer = ptr
    }

    deinit { close() }
    func close() {
        media?.stop()
        stage = .closed
        binding = nil
        control = nil
        pending = Data()
        sc_free(peer)
        peer = nil
    }

    // Convert the monotonic deadline once without granting extra time for
    // scheduling, TLS or key derivation. Native checks include system sleep.
    private func nativeDeadline() throws -> UInt64 {
        guard let deadline else { throw Failure.state }
        return try Self.nativeDeadline(deadline)
    }
    static func nativeDeadline(_ deadline: ContinuousClock.Instant) throws -> UInt64 {
        let base = SCMediaClock()
        let d = ContinuousClock.now.duration(to: deadline).components
        guard d.seconds >= 0, d.seconds <= 35, d.attoseconds >= 0 else { throw Failure.expired }
        let ns = UInt64(d.seconds)*1_000_000_000 + UInt64(d.attoseconds)/1_000_000_000
        guard ns > 0, ns <= 35_000_000_000, base <= UInt64.max-ns else { throw Failure.expired }
        return base + ns
    }

    func check() throws {
        try Task.checkCancellation()
        guard stage != .closed, peer != nil else { throw Failure.state }
        if ContinuousClock.now >= limit { throw Failure.expired }
        if let deadline, ContinuousClock.now >= deadline { throw Failure.expired }
        if let media, media.failure != 0 {
            guard (stage == .pausing || stage == .paused), media.stopped() else { throw Failure.media }
        }
    }

    func start(_ verified: V.Verified) throws {
        guard stage == .fresh, verified.own == spki else { throw Failure.approval }
        binding = verified
        deadline = verified.deadline
        try check()
        control = try MediaControl(slot: verified.slot, transcript: verified.transcript)
        guard sc_start(peer, verified.client ? 1 : 0, Array(verified.peer), verified.peer.count,
                       UInt32(verified.slot), Array(verified.transcript), verified.transcript.count) == 1
        else { throw Failure.channel }
        stage = .handshake
        try pump()
    }

    func ingest(_ chunk: Data) throws {
        try check()
        guard (1...8192).contains(chunk.count), sc_receive(peer, Array(chunk), chunk.count) == 1
        else { throw Failure.channel }
        try pump()
    }

    func drain() throws -> [Data] {
        try check()
        return try takeOutput()
    }

    // The caller has already revoked the native gate. Local termination never
    // waits for the other endpoint and never treats EOF as a successful close.
    func finish() throws -> [Data] {
        guard let peer else { throw Failure.state }
        let state = sc_state(peer)
        guard state == SC_VERIFIED || state == SC_PEER_ENDED else { return [] }
        if !remoteAlert && !remoteClose && generation != 0 {
            guard let control else { throw Failure.state }
            let frame = try control.encode(.close,generation)
            guard sc_send_control(peer,Array(frame),frame.count) == 1 else { throw Failure.channel }
        }
        guard sc_shutdown(peer) == 1 else { throw Failure.channel }
        return try takeOutput()
    }

    private func takeOutput() throws -> [Data] {
        var output: [Data] = []
        var block = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = sc_drain(peer, &block, block.count)
            guard n >= 0 else { throw Failure.channel }
            if n == 0 { return output }
            guard output.count < 8 else { throw Failure.channel }
            output.append(Data(block.prefix(Int(n))))
        }
    }

    private func send(_ type: MediaControl.Kind, _ payload: Data = Data()) throws {
        try check()
        guard let control else { throw Failure.state }
        let bytes = try control.encode(type, generation, payload)
        guard sc_send_control(peer, Array(bytes), bytes.count) == 1 else { throw Failure.channel }
    }

    private func pump() throws {
        if stage == .handshake {
            guard sc_step(peer) == 1 else { throw Failure.channel }
            if sc_state(peer) != SC_VERIFIED { return }
            try send(.confirm)
            stage = .confirming
        }
        var block = [UInt8](repeating: 0, count: 514)
        while true {
            let n = sc_read_control(peer, &block, block.count)
            if n == -2 {
                guard pending.isEmpty else { throw Failure.control }
                remoteAlert = true
                media?.stop()
                return
            }
            guard n >= 0 else { throw Failure.channel }
            if n == 0 { return }
            guard !remoteClose else { throw Failure.control }
            pending.append(contentsOf: block.prefix(Int(n)))
            try consume()
        }
    }

    private func consume() throws {
        guard let binding, let control else { throw Failure.state }
        while !pending.isEmpty {
            try check()
            let n = generation
            if n > 0 {
                // A close may arrive in place of any next generation-bound
                // message. Preserve its partial prefix between TLS reads.
                if pending.count <= 2, Data([0,38]).starts(with: pending) { return }
                if pending.count >= 3, pending.dropFirst(2).first == MediaControl.Kind.close.rawValue {
                    guard try control.take(&pending,.close,n) != nil else { return }
                    guard pending.isEmpty else { throw Failure.control }
                    remoteClose = true
                    media?.stop()
                    return
                }
            }
            switch stage {
            case .confirming:
                guard try control.take(&pending, .confirm, 0) != nil else { return }
                try send(.accept)
                stage = .accepting
            case .accepting:
                guard try control.take(&pending, .accept, 0) != nil else { return }
                stage = .accepted
            case .accepted, .resuming:
                guard !binding.client, n < UInt32.max else { throw Failure.control }
                _ = try control.take(&pending, .start, n+1, MediaControl.recovery(recovery), waiting: true)
                return
            case .matching:
                let expected = try MediaControl.recovery(recovery)
                guard try control.take(&pending, binding.client ? .match : .start, n, expected) != nil
                else { return }
                if !binding.client { try send(.match, expected) }
                guard media == nil else { throw Failure.state }
                g = try V.generation(binding.transcript, number: n, recovery: recovery)
                let id = Data(expected.dropFirst())
                guard let peer, let gate = SCProtectedGate(peer: peer, generation: n, context: g, recovery: id,
                                                 deadline: try nativeDeadline()) else { throw Failure.media }
                media = gate
                stage = .matched
            case .matched, .tracking:
                guard let sid = try control.take(&pending, .track, n, g, waiting: stage == .matched)
                else { return }
                guard let localSID, let remote = String(data: sid, encoding: .ascii) else { throw Failure.control }
                b = try MediaControl.tracks(g, binding.slot == 1 ? [localSID,remote] : [remote,localSID])
                remoteSID = remote
                stage = .binding
            case .binding, .arming:
                guard try control.take(&pending, .armed, n, b, waiting: stage == .binding) != nil else { return }
                guard media?.arm() == true else { throw Failure.media }
                stage = .probes
            case .probes, .ready:
                guard try control.take(&pending, .ready, n, b, waiting: stage == .probes) != nil else { return }
                stage = .refreshing
            case .refreshing, .activating:
                guard let bytes = try control.take(&pending, .active, n, b + Data([3-binding.slot]),
                                                   suffix: 8, waiting: stage == .refreshing) else { return }
                let remote = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard let last, media?.commit(remote) == true else { throw Failure.media }
                let ordered = binding.slot == 1 ? [last, remote] : [remote, last]
                b += V.be(ordered[0]) + V.be(ordered[1])
                try send(.receipt, b)
                stage = .receipt
            case .receipt:
                guard try control.take(&pending, .receipt, n, b) != nil else { return }
                stage = .confirmed
            case .released, .pausing:
                guard try control.take(&pending, .pause, n) != nil else { return }
                if stage == .released { try pause() }
                stage = .paused
            case .paused, .parking:
                guard pauseSent else { throw Failure.control }
                guard try control.take(&pending, .parked, n, waiting: stage == .paused) != nil else { return }
                stage = .parked
            case .parked, .replacing:
                guard (stage == .replacing) == binding.client,
                      try control.take(&pending, .tokenDone, n) != nil else {
                    if (stage == .replacing) != binding.client { throw Failure.recovery }
                    return
                }
                stage = binding.client ? .replaced : .replacing
            case .replaced, .available:
                let id = stage == .available ? try MediaControl.recovery(recovery) : Data([1])
                guard try control.take(&pending, .available, n, id, suffix: stage == .available ? 0 : 16,
                                       waiting: stage == .replaced) != nil else { return }
                stage = .resuming
            default: throw Failure.control
            }
        }
    }

    // The service adapter supplies fresh, locally authorized snapshots. It
    // cannot supply G, B, a counter floor, media material or a peer response.
    private func requireGrant(_ grant: Grant, generation n: UInt32, current: Bool) throws {
        try check()
        guard let binding, grant.callID == binding.callID, grant.slot == binding.slot,
              grant.generation == n, grant.revision > revision, grant.deadline > .now,
              grant.foreground, grant.intent, grant.permission, grant.presence,
              !current || (grant.sessionID == tokenSession && recovery == grant.recoveryID)
        else { throw Failure.grant }
        _ = try V.uuid(grant.sessionID)
    }

    // Reject a known denial before any SDK suspension. A nearer deadline
    // takes effect immediately. Only completed checks may extend the lease
    // or consume a revision. validate() checks the grant again after awaits.
    func preflight(_ grant: Grant) throws {
        guard stage == .refreshing || stage == .confirmed || stage == .released,
              let media, let previous = deadline else { throw Failure.state }
        try requireGrant(grant, generation:generation, current:true)
        if stage == .released { try checkRenewalTime(grant) }
        if grant.deadline < previous {
            deadline = grant.deadline
            // A concurrent read may already have installed an even earlier
            // native deadline while the actor was suspended. Never extend
            // that bound until a fresh sample and final grant validation.
            guard media.shorten(try nativeDeadline()) else { throw Failure.expired }
        }
    }

    private func validate(_ grant: Grant, generation n: UInt32, current: Bool = true,
                          ceiling: ContinuousClock.Instant? = nil) throws {
        try requireGrant(grant, generation:n, current:current)
        guard let binding else { throw Failure.state }
        revision = grant.revision
        // A setup refresh can only shorten the initial approval lease.
        deadline = min(stage == .released ? limit : deadline ?? binding.deadline,
                       grant.deadline, ceiling ?? limit)
        if let media, !media.renew(try nativeDeadline()) { throw Failure.expired }
    }
    func begin(_ grant: Grant) throws {
        guard let binding, generation < UInt32.max, media == nil,
              stage == .accepted || stage == .resuming else { throw Failure.state }
        if stage == .accepted {
            guard generation == 0, grant.recoveryID == nil, usedTokens.insert(grant.sessionID).inserted
            else { throw Failure.grant }
            tokenSession = grant.sessionID
        }
        try validate(grant, generation: generation+1)
        generation += 1
        pauseSent = false
        localSID = nil
        remoteSID = nil
        last = nil
        if binding.client { try send(.start, MediaControl.recovery(recovery)) }
        stage = .matching
        try consume()
    }
    func track(_ sid: String) throws {
        guard stage == .matched else { throw Failure.state }
        try send(.track, g + MediaControl.sid(sid))
        localSID = sid
        stage = .tracking
        try consume()
    }
    func armed() throws {
        guard stage == .binding else { throw Failure.state }
        try send(.armed,b)
        stage = .arming
        try consume()
    }
    func ready() throws {
        guard stage == .probes, media?.ready() == true else { throw Failure.state }
        try send(.ready,b)
        stage = .ready
        try consume()
    }
    func activate(_ grant: Grant) throws {
        guard stage == .refreshing, let binding else { throw Failure.state }
        try validate(grant, generation: generation)
        guard let end = media?.freeze()?.uint64Value else { throw Failure.media }
        last = end
        try send(.active, b + Data([binding.slot]) + V.be(end))
        stage = .activating
        try consume()
    }
    func release(_ grant: Grant) throws {
        guard stage == .confirmed, pending.isEmpty else { throw Failure.state }
        try validate(grant, generation: generation)
        guard media?.releaseInput() == true else { throw Failure.media }
        stage = .released
    }
    private func checkRenewalTime(_ grant: Grant) throws {
        let now = ContinuousClock.now
        guard grant.requestedAt <= now, now < grant.requestedAt + .seconds(1),
              grant.deadline <= grant.requestedAt + .seconds(35) else { throw Failure.grant }
    }
    func renew(_ grant: Grant, ceiling: ContinuousClock.Instant?) throws {
        guard stage == .released, media?.permitsRender() == true else { throw Failure.grant }
        try checkRenewalTime(grant)
        try validate(grant,generation:generation,ceiling:ceiling)
    }
    func pause() throws {
        guard stage == .released, let media else { throw Failure.state }
        guard media.beginPause() else { throw Failure.media }
        stage = .pausing
    }
    func acknowledgePause() throws {
        guard stage == .pausing || stage == .paused, media?.stopped() == true,
              !remoteAlert, !remoteClose else { throw Failure.recovery }
        if !pauseSent {
            try send(.pause)
            pauseSent = true
        }
    }
    func parked() throws {
        guard stage == .paused, pauseSent, media?.safeToPark() == true else { throw Failure.recovery }
        media = nil
        try send(.parked)
        stage = .parking
        try consume()
    }
    func replaced(_ grant: Grant) throws {
        guard let binding, stage == (binding.client ? .parked : .replacing),
              generation < UInt32.max, usedTokens.insert(grant.sessionID).inserted else { throw Failure.recovery }
        try validate(grant, generation: generation+1, current: false)
        tokenSession = grant.sessionID
        try send(.tokenDone)
        stage = binding.client ? .replacing : .replaced
        try consume()
    }
    func available(_ grant: Grant) throws {
        guard stage == .replaced, generation < UInt32.max, grant.sessionID == tokenSession,
              let id = grant.recoveryID, retiredIDs.insert(id).inserted else { throw Failure.recovery }
        recovery = id
        try validate(grant, generation: generation+1)
        try send(.available, MediaControl.recovery(id))
        stage = .available
        try consume()
    }
}
