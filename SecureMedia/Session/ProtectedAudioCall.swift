import AVFoundation
import CryptoKit
import Foundation
import Synchronization
internal import LiveKit
internal import CProtectedMedia

// The service owner submits one event at a time. The only network bytes this
// API returns are opaque TLS records. Local hangup may interrupt any await.
public actor ProtectedAudioCall {
    public enum Event: Sendable {
        case start(CallConsent)
        case wire(Data)
        case begin(MediaGrant, token: String)
        case poll
        case activate(MediaGrant)
        case release(MediaGrant)
        case renew(MediaGrant)
        case finish
        case endOfStream
        case pause
        case replaced(MediaGrant, token: String)
        case available(MediaGrant)
        case resume(MediaGrant)
    }
    public enum End: String, Sendable { case local, peerControl, peerAlert, peerControlAndAlert }
    public struct Output: Sendable {
        public let end: End?
        public let phase: ProtectedStage
        public let generation: UInt32
        public let wire: [Data]
        public let encoded, submitted, droppedBeforePacer: UInt64
        public let sealed, sent, received, probes, inserted, discarded: UInt64
        public let inputAdmitted, playoutAdmitted: Bool
        public let systemInputRunning: Bool
        /// Start of the last matched send, receiver RTP and authenticated
        /// decoder sample. Never set by setup traffic or a lease response.
        public let duplexProgress: (at: ContinuousClock.Instant, sent: UInt64, inserted: UInt64)?
    }
    /// Available only after confirmed local shutdown. These labels come
    /// from fixed local choices, never from an SDK error, peer or service.
    public struct Retirement: Sendable {
        public let checkpoint, outcome: String
        public let generation: UInt32
        public let released: Bool
        public let sealed, sent, received, inserted: UInt64
    }
    public private(set) var retirement: Retirement?
    private var checkpoint = "consent"
    private var outcome = "closed"
    private var released = false
    enum Refusal: String, Error { case interrupted, busy, stage, room, track, grant, attachment, timeout, engine, progress }
    private let session: CallSecuritySession
    private let systemInput: Bool
    private struct Admission: Sendable {
        var closed = false
        var gate: SCProtectedGate?
        var restriction: (observed: ContinuousClock.Instant, deadline: ContinuousClock.Instant)?
        var engine: AudioEngineLease?
        var operation: Task<Output,any Error>?
    }
    private let fence = Mutex(Admission())
    public nonisolated let publicKey: Data
    private var prepared: Data?
    private var busy = false
    private var engine: AudioEngineLease?
    private var closingWaiters: [CheckedContinuation<Void,Never>] = []
    private var sampledAt: ContinuousClock.Instant?
    private var duplexProgress: (at: ContinuousClock.Instant, sent: UInt64, inserted: UInt64)?
    private var sampledSends: UInt64 = 0
    private var credential: String?
    private var credentialHashes: Set<SHA256.Digest> = []
    private var room: Room?
    private var local: LocalAudioTrack?
    private var remote: RemoteAudioTrack?
    private var localSID: String?
    private var participants: (local: String, remote: String)?
    private var proof = ReceiverProgress()
    private var launched: ContinuousClock.Instant?

    /// Simulator consumers default to manual rendering. A qualification
    /// client cannot turn a synthetic call into a microphone call midstream.
    public init() throws {
        let session = try CallSecuritySession()
        self.session = session
        publicKey = session.spki
        #if targetEnvironment(simulator)
        systemInput = false
        #else
        systemInput = true
        #endif
    }

    /// Select the normal OS input path before creating the approval key.
    /// This does not request permission or start any audio.
    public static func microphoneCall() throws -> ProtectedAudioCall {
        try ProtectedAudioCall(microphoneSession: CallSecuritySession())
    }

    private init(microphoneSession session: CallSecuritySession) {
        self.session = session
        systemInput = true
        publicKey = session.spki
    }

    private func checkPermission() throws {
        guard !systemInput || AVAudioApplication.shared.recordPermission == .granted else {
            throw Refusal.grant
        }
    }

    /// Repeatable only for the identical approval on this attempt. The caller
    /// owns the single signing operation and supplies a fresh clock sample at
    /// each checkpoint. No signing credential crosses this boundary.
    public func approval(for descriptor: CallDescriptor, challengeID: String, issuedAt: UInt64,
                         expires: UInt64, nonce: Data, payload: String, now: UInt64) throws -> String {
        try check()
        guard !busy, session.stage == .fresh else { throw Refusal.stage }
        let call = try descriptor.checked()
        let challenge = ApprovalV3.Consent(slot:descriptor.ownSlot, challenge:challengeID, issued:issuedAt,
                                           expiry:expires, nonce:nonce, spki:publicKey)
        try ApprovalV3.checkChallenge(challenge,now:now)
        let bytes = try ApprovalV3.message(call,challenge)
        guard bytes.count == 224, payload.utf8.elementsEqual(bytes),
              prepared == nil || prepared == bytes else { throw ApprovalV3.Rejection.submission }
        try check()
        prepared = bytes
        return String(decoding:bytes,as:UTF8.self)
    }

    // Called from cancellation and local lifecycle callbacks without waiting
    // on an actor blocked inside the transport or a suspended SDK operation.
    public nonisolated func revoke() { interrupt(cancel:true) }

    /// A newer read can narrow authority while a statistics request is
    /// suspended. This path can never grant time or release a closed gate.
    public nonisolated func shortenLease(to deadline: ContinuousClock.Instant) {
        fence.withLock { state in
            guard !state.closed else { return }
            state.restriction = (.now,deadline)
            if let gate = state.gate {
                _ = gate.shorten((try? CallSecuritySession.nativeDeadline(deadline)) ?? 0)
            }
        }
    }

    private nonisolated func interrupt(cancel: Bool) {
        let state = fence.withLock { value in
            value.closed = true
            return value
        }
        state.gate?.stop()
        state.engine?.interrupt()
        if cancel { state.operation?.cancel() }
    }
    deinit {
        let activeEngine = engine
        let activeRoom = room
        revoke()
        if let activeEngine {
            Task { try? await activeEngine.disconnect(activeRoom) }
        }
    }

    // A second caller waits for the outstanding SDK operation to unwind.
    // A false result retains exclusive ownership until a confirmed retry.
    @discardableResult public func close() async -> Bool {
        revoke()
        while busy { await withCheckedContinuation { closingWaiters.append($0) } }
        busy = true
        defer { leave() }
        return await terminate()
    }
    private func leave() {
        busy = false
        let waiters = closingWaiters
        closingWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    private func terminate() async -> Bool {
        session.close()
        prepared = nil
        credential = nil
        do { try await tearDown() }
        catch { return false }
        if retirement == nil {
            let gate = session.media
            guard gate?.drained() != false, gate?.permitsCapture() != true,
                  gate?.permitsRender() != true else { return false }
            retirement = Retirement(checkpoint:checkpoint, outcome:outcome, generation:session.generation,
                                    released:released, sealed:gate?.protectedFrames ?? 0,
                                    sent:gate?.sentFrames ?? 0, received:gate?.receivedFrames ?? 0,
                                    inserted:gate?.decodedFrames ?? 0)
        }
        return true
    }
    private func check() throws {
        guard !fence.withLock({ $0.closed }) else { throw Refusal.interrupted }
        try session.check()
        if room?.protectedRetirementFailed == true { throw Refusal.room }
    }
    public func advance(_ event: Event) async throws -> Output {
        guard !busy else { revoke(); throw Refusal.busy }
        busy = true
        // A nonisolated hangup needs a handle to interrupt a suspended SDK
        // call. Exactly one task runs. Always join it before releasing busy.
        let operation = Task { try await process(event) }
        let closed = fence.withLock { state in
            state.operation = operation
            return state.closed
        }
        if closed { operation.cancel() }
        defer {
            fence.withLock { $0.operation = nil }
            leave()
        }
        do {
            let output = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: { self.revoke() }
            if output.phase != .closed { try check() }
            return output
        } catch {
            revoke()
            switch error {
            case let refusal as Refusal: outcome = refusal.rawValue
            case let failure as CallSecuritySession.Failure: outcome = failure.rawValue
            case is CancellationError: outcome = "cancelled"
            case is ReceiverProgress.Invalid: outcome = "progress"
            default: outcome = "operation"
            }
            guard await terminate() else { throw Refusal.engine }
            throw error
        }
    }
    private func process(_ event: Event) async throws -> Output {
        try check()
        checkpoint = session.stage.rawValue
        if case .finish = event { return try await finish() }
        try await handle(event)
        if session.remoteClose || session.remoteAlert { return try await finish() }
        try check()
        return try report()
    }
    private func finish() async throws -> Output {
        interrupt(cancel:false)
        let end: End = session.remoteClose ? (session.remoteAlert ? .peerControlAndAlert : .peerControl)
            : (session.remoteAlert ? .peerAlert : .local)
        let final = try session.finish()
        guard await terminate() else { throw Refusal.engine }
        return try report(final:final,end:end)
    }
    private func report(final: [Data]? = nil, end: End? = nil) throws -> Output {
        let gate = session.media
        let wire = try final ?? session.drain()
        let running = engine?.systemInputRunning == true
        guard running == (systemInput && session.stage == .released) else { throw Refusal.engine }
        return Output(end:end, phase:session.stage, generation:session.generation, wire:wire,
                      encoded:gate?.encodedFrames ?? 0, submitted:gate?.submittedFrames ?? 0,
                      droppedBeforePacer:gate?.discardedEncodes ?? 0,
                      sealed:gate?.protectedFrames ?? 0, sent:gate?.sentFrames ?? 0,
                      received:gate?.receivedFrames ?? 0, probes:gate?.acceptedProbes ?? 0,
                      inserted:gate?.decodedFrames ?? 0, discarded:gate?.discardedFrames ?? 0,
                      inputAdmitted:gate?.permitsCapture() == true, playoutAdmitted:gate?.permitsRender() == true,
                      systemInputRunning:running,
                      duplexProgress:session.stage == .released ? duplexProgress : nil)
    }
    private func store(_ token: String) throws {
        guard credential == nil, (1...16384).contains(token.utf8.count),
              credentialHashes.insert(SHA256.hash(data:Data(token.utf8))).inserted else { throw Refusal.grant }
        credential = token
    }
    private func handle(_ event: Event) async throws {
        switch event {
        case .start(let consent):
            guard prepared == consent.localMessage else { throw ApprovalV3.Rejection.submission }
            try session.start(consent.verified)
            prepared = nil
        case .wire(let chunk):
            try session.ingest(chunk)
            if session.remoteClose || session.remoteAlert { return }
        case .endOfStream: throw CallSecuritySession.Failure.channel
        case .finish: throw Refusal.stage
        case .poll:
            if session.stage == .released {
                if let sampledAt, ContinuousClock.now < sampledAt + .milliseconds(100) { break }
                _ = try await sampleDuplex()
            }
        case .begin(let grant,let token):
            guard session.stage == .accepted else { throw Refusal.stage }
            try checkPermission()
            try store(token)
            try session.begin(grant)
        case .activate(let grant):
            checkpoint = "activation"
            guard session.stage == .refreshing, let gate = session.media else { throw Refusal.stage }
            try checkPermission()
            try session.preflight(grant)
            try await validateBinding()
            try proof.requireFresh()
            guard gate.beginProbeDrain() else { throw CallSecuritySession.Failure.media }
            while !gate.probesDrained() {
                try check()
                try await Task.sleep(for:.milliseconds(1))
            }
            try check()
            try inspectTracks()
            try proof.requireFresh()
            try session.activate(grant)
        case .release(let grant):
            checkpoint = "release"
            guard session.stage == .confirmed, let gate = session.media, let engine else { throw Refusal.stage }
            try session.preflight(grant)
            try await validateBinding()
            try proof.requireFresh()
            if systemInput {
                try checkPermission()
                try await engine.configure(manual:false)
                try await validateBinding()
                try checkPermission()
                try proof.requireFresh()
            }
            try check()
            try proof.beginDuplex()
            sampledSends = gate.sentFrames
            try session.release(grant)
            released = true
            guard gate.permitsCapture() else { throw Refusal.engine }
            if systemInput { try await engine.start(probes:false) }
            try await validateBinding()
            try checkPermission()
        case .renew(let grant):
            checkpoint = "renewal"
            guard session.stage == .released else { throw Refusal.stage }
            try session.preflight(grant)
            // The RTP snapshot can lag a decoder callback. Resample only
            // inside the original service, media and lease deadlines.
            let until = min(ContinuousClock.now + .milliseconds(500),grant.requestedAt + .seconds(1))
            while true {
                try check()
                guard ContinuousClock.now < until else { throw Refusal.progress }
                if try await sampleDuplex() { break }
                try await Task.sleep(for:.milliseconds(25))
            }
            guard ContinuousClock.now < until else { throw Refusal.progress }
            try checkPermission()
            try fence.withLock { state in
                guard !state.closed else { throw Refusal.interrupted }
                let limit = state.restriction.flatMap { $0.observed >= grant.requestedAt ? $0.deadline : nil }
                try session.renew(grant,ceiling:limit)
                if limit == nil { state.restriction = nil }
            }
        case .pause:
            try session.pause()
        case .replaced(let grant,let token):
            try store(token)
            try session.replaced(grant)
        case .available(let grant): try session.available(grant)
        case .resume(let grant):
            guard session.stage == .resuming, credential != nil else { throw Refusal.stage }
            try session.begin(grant)
        }
        if let gate = session.media {
            let closed = fence.withLock { value in
                if value.gate !== gate {
                    value.gate = gate
                    if let restriction = value.restriction {
                        _ = gate.shorten((try? CallSecuritySession.nativeDeadline(restriction.deadline)) ?? 0)
                    }
                }
                return value.closed
            }
            if closed { gate.stop(); throw Refusal.interrupted }
        }
        // Local effects may make a single buffered next message consumable.
        // Stop as soon as a service decision or a peer response is needed.
        switch session.stage {
        case .matched: try await publish()
        case .binding: try await subscribe()
        case .probes, .ready:
            try await probe()
        case .pausing, .paused:
            guard let gate = session.media, let engine else { throw Refusal.engine }
            // The native 100 ms deadline includes time suspended by the OS.
            // No PAUSE output may leave this actor until settlement.
            while !gate.finishPause() {
                try check()
                guard gate.failure == 0 else { throw CallSecuritySession.Failure.media }
                try await Task.sleep(for:.milliseconds(1))
            }
            try await engine.park()
            try check()
            try session.acknowledgePause()
            if session.stage == .paused {
                let retiring = room
                try await tearDown()
                guard retiring?.protectedRetirementFailed == false else { throw Refusal.room }
                try session.parked()
            }
        case .released: try inspectTracks()
        default: break
        }
    }
    private func sampleDuplex() async throws -> Bool {
        guard session.stage == .released, let gate = session.media, let remote else { throw Refusal.stage }
        try checkPermission()
        try await validateBinding()
        let nativeStart = SCMediaClock()
        let since = ContinuousClock.now
        sampledAt = since
        let sent = gate.sentFrames, inserted = gate.decodedFrames
        let stats = await remote.currentInboundStatistics()
        try await validateBinding()
        try checkPermission()
        guard let stats else { return false }
        try proof.observe(stats,authenticated:inserted,since:since)
        guard proof.latest == since, sent > sampledSends else { return false }
        try proof.requireFresh()
        guard gate.confirmDuplex(nativeStart,sent:sent,inserted:inserted) else { throw Refusal.progress }
        sampledSends = sent
        // Counters may already be higher after the stats await. Keep the
        // exact pair confirmed by the gate, separate from the live totals.
        duplexProgress = (since, sent, inserted)
        return true
    }
    private func publish() async throws {
        checkpoint = "connection"
        guard let binding = session.binding, let token = credential,
              room == nil, let gate = session.media else { throw Refusal.stage }
        credential = nil
        let origin = binding.mediaOrigin
        try checkPermission()
        let engine = try AudioEngineLease(gate, systemInput: systemInput)
        self.engine = engine
        fence.withLock { $0.engine = engine }
        try check()
        guard gate.reserve() else { throw Refusal.attachment }
        let audio = AudioManager.shared
        try await engine.configure(manual:true)
        try check()
        let room = Room()
        self.room = room
        let me = binding.participants[Int(binding.slot)-1], other = binding.participants[2-Int(binding.slot)]
        try room.protectedBegin(me:me,other:other)
        try await room.connect(url:origin, token:token,
                               connectOptions:ConnectOptions(autoSubscribe:false, reconnectAttempts:0))
        try check()
        guard room.name == "securecom-" + binding.callID,
              room.localParticipant.identity?.stringValue == me,
              room.localParticipant.trackPublications.isEmpty, room.e2eeManager == nil,
              !room.protectedTrailer.isEmpty, audio.isManualRenderingMode,
              !audio.engineAvailability.isInputAvailable, !gate.permitsCapture()
        else { throw Refusal.room }
        let source = await LocalAudioTrack.createTrack(options: AudioCaptureOptions(
            echoCancellation:false,autoGainControl:false,noiseSuppression:false))
        try check()
        local = source
        checkpoint = "publication"
        let pub = try await room.localParticipant.publish(audioTrack:source,
            options:AudioPublishOptions(encoding:AudioEncoding(maxBitrate:64000),dtx:false,red:false))
        try check()
        guard pub.source == .microphone, pub.encryptionType == .custom, pub.protectedVerified,
              pub.track === source, !audio.engineAvailability.isInputAvailable else { throw Refusal.track }
        localSID = pub.sid.stringValue
        try session.track(pub.sid.stringValue)
    }

    private func subscribe() async throws {
        checkpoint = "peerTrack"
        guard let binding = session.binding, let room, let local, let localSID,
              let gate = session.media, let sid = session.remoteSID,
              let owner = room.localParticipant.sid?.stringValue else { throw Refusal.stage }
        let other = binding.participants[2-Int(binding.slot)]
        let until = ContinuousClock.now.advanced(by:.seconds(6))
        var requested = false
        while ContinuousClock.now < until {
            try check()
            guard room.connectionState == .connected, room.remoteParticipants.count <= 1 else { throw Refusal.room }
            if let peer = room.remoteParticipants.values.first {
                guard peer.identity?.stringValue == other, let peerSID = peer.sid?.stringValue,
                      peerSID != owner, peer.trackPublications.count <= 1 else { throw Refusal.room }
                if let pub = peer.audioTracks.first as? RemoteTrackPublication {
                    guard pub.sid.stringValue == sid, pub.source == .microphone,
                          pub.encryptionType == .custom, pub.protectedVerified else { throw Refusal.track }
                    if !requested {
                        participants = (owner,peerSID)
                        room.protectedWatch(local:local,owner:owner,other:other,peerSID:peerSID,
                                            trackSID:sid,localSID:localSID) { gate.invalidate() }
                        try check()
                        checkpoint = "subscription"
                        try await pub.set(subscribed:true)
                        try check()
                        requested = true
                    }
                    if let track = pub.track as? RemoteAudioTrack, track.protectedReceiverInstalled {
                        remote = track
                        room.protectedWatchReceiver(track)
                        checkpoint = "senderSource"
                        try await waitForSender(local, until:until)
                        checkpoint = "initialTransport"
                        try await waitForTransports(room, until:until)
                        checkpoint = "attachment"
                        guard try await local.protectedSenderReady else { throw Refusal.attachment }
                        try inspectTracks()
                        guard ContinuousClock.now < until else { throw Refusal.timeout }
                        let trailer = room.protectedTrailer
                        guard await local.protectedBind(remote:track, {
                            gate.attachSender($0,receiver:$1,trailer:trailer)
                        }) else { throw Refusal.attachment }
                        checkpoint = "attachmentMatch"
                        try await validateBinding()
                        guard ContinuousClock.now < until else { throw Refusal.timeout }
                        checkpoint = "arm"
                        try session.armed()
                        return
                    }
                }
            }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw Refusal.timeout
    }

    // Binding is one-shot. Wait only for the initial sender source, with
    // both track watchers installed and the original subscription deadline.
    // No encoder, decoder or probe may start during this wait.
    private func waitForSender(_ local: LocalAudioTrack, until: ContinuousClock.Instant) async throws {
        while ContinuousClock.now < until {
            try inspectTracks()
            let ready = try await local.protectedSenderReady
            try inspectTracks()
            guard ContinuousClock.now < until else { break }
            if ready { return }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw Refusal.timeout
    }

    // Track publication and an assigned sender do not guarantee that
    // both peer connections have finished their initial negotiation.
    // Wait with both watchers in place, before the one-shot native bind.
    private func waitForTransports(_ room: Room, until: ContinuousClock.Instant) async throws {
        while ContinuousClock.now < until {
            try inspectTracks()
            let ready: Bool
            do { ready = try await room.protectedReadyToAttach }
            catch { throw Refusal.attachment }
            try inspectTracks()
            guard ContinuousClock.now < until else { break }
            if ready { return }
            try await Task.sleep(for:.milliseconds(15))
        }
        throw Refusal.timeout
    }

    private func inspectTracks() throws {
        try check()
        guard let room, let local, let remote, let participants, let binding = session.binding,
              room.connectionState == .connected, room.name == "securecom-" + binding.callID,
              room.localParticipant.sid?.stringValue == participants.local,
              room.localParticipant.identity?.stringValue == binding.participants[Int(binding.slot)-1],
              room.localParticipant.trackPublications.count == 1,
              let own = room.localParticipant.audioTracks.first, own.sid.stringValue == localSID,
              own.track === local, own.protectedVerified, room.e2eeManager == nil,
              room.remoteParticipants.count == 1, let peer = room.remoteParticipants.values.first,
              peer.identity?.stringValue == binding.participants[2-Int(binding.slot)],
              peer.sid?.stringValue == participants.remote, peer.trackPublications.count == 1,
              let pub = peer.audioTracks.first, pub.sid.stringValue == session.remoteSID,
              pub.track === remote, pub.protectedVerified else { throw Refusal.track }
    }
    private func validateBinding() async throws {
        try inspectTracks()
        guard let local, let remote, let gate = session.media, let room, await room.protectedConnected,
              await local.protectedBind(remote:remote, { gate.matchesSender($0,receiver:$1) })
        else { throw Refusal.attachment }
        try inspectTracks()
    }
    private func probe() async throws {
        checkpoint = "probe"
        guard let remote, let gate = session.media, !gate.permitsCapture(), !gate.permitsRender()
        else { throw Refusal.engine }
        if launched == nil {
            try await validateBinding()
            guard let engine, AudioManager.shared.isManualRenderingMode else { throw Refusal.engine }
            launched = .now
            try await engine.start(probes:true)
            try await validateBinding()
        }
        guard let launched, ContinuousClock.now < launched.advanced(by:.seconds(session.generation == 1 ? 4 : 2))
        else { throw Refusal.timeout }
        try inspectTracks()
        let since = ContinuousClock.now
        if let stats = await remote.currentInboundStatistics() {
            try inspectTracks()
            guard ContinuousClock.now < launched.advanced(by:.seconds(session.generation == 1 ? 4 : 2))
            else { throw Refusal.timeout }
            try proof.observe(stats,authenticated:gate.acceptedProbes,since:since)
        }
        if session.stage == .probes, proof.complete, gate.ready() { try session.ready() }
    }
    private func tearDown() async throws {
        guard let engine else { return }
        session.media?.stop()
        try await engine.disconnect(room)
        room = nil
        local = nil
        remote = nil
        localSID = nil
        participants = nil
        launched = nil
        proof = ReceiverProgress()
        sampledAt = nil
        duplexProgress = nil
        sampledSends = 0
        if session.stage != .closed { released = false }
        fence.withLock { $0.gate = nil; $0.engine = nil }
        self.engine = nil
    }
}

private extension ReceiverProgress {
    mutating func observe(_ stats: TrackStatistics, authenticated: UInt64, since now: ContinuousClock.Instant) throws {
        let values = stats.inboundRtpStream
        if values.isEmpty { return }
        guard values.count == 1, let item = values.first, let source = item.ssrc,
              let packets = item.packetsReceived else { throw ProtectedAudioCall.Refusal.progress }
        try observe(id:item.id, source:source, stamp:item.timestamp, packets:packets,
                    authenticated:authenticated, started:now, completed:.now)
    }
}
