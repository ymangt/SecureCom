import AVFAudio
import Foundation
import LiveKit
import Observation

nonisolated struct AudioAccess: Decodable {
    let url: String
    let token: String
    var presenceID: String?
    var recoveryID: String?
}

private struct AudioDisconnected: Error {}

struct AudioFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Packet counters are cumulative. A pause can mean silence in a connected room.
struct AudioActivity {
    enum Activation: String {
        case starting = "Starting microphone…"
        case restoring = "Restoring microphone…"
    }

    static let stallLimit: Duration = .seconds(2)
    let attempt: AudioAttempt
    var status: String
    let canRetry: Bool
    private(set) var monitoring = false
    private(set) var microphonePublished = false
    private(set) var receivedPackets: UInt64 = 0
    private(set) var isLive = false
    private(set) var paused = false
    private(set) var activation: Activation?
    private var pauseStamp: Double?
    private var recoveryAdvance: Double?

    // Input can start inside publish(). Keep the recovery gate closed until
    // publish returns, and the disclosure visible until the next room sample.
    mutating func beginPublication() {
        let phase: Activation = paused ? .restoring : .starting
        activation = phase
        status = phase.rawValue
    }

    mutating func pause() {
        if let previousStamp { pauseStamp = previousStamp }
        activation = nil
        paused = true
        progressed = false
        recoveryAdvance = nil
        monitoring = true
        microphonePublished = false
        isLive = false
        lastProgress = nil
        previousStamp = nil
        previousCount = nil
        receivedPackets = 0
        status = "Mic off · Waiting for peer audio"
    }

    mutating func resume() {
        paused = false
        pauseStamp = nil
        recoveryAdvance = nil
    }

    // A new receiver or SSRC must establish its own baseline.
    private var stream: String?
    private var peerTrack: ObjectIdentifier?
    private var previousCount: UInt64?
    private var previousStamp: Double?
    private(set) var progressed = false
    private var lastProgress: ContinuousClock.Instant?

    init(attempt: AudioAttempt, status: String = "Checking microphone permission…", canRetry: Bool = false) {
        self.attempt = attempt
        self.status = status
        self.canRetry = canRetry
    }

    mutating func reconnect() {
        self = AudioActivity(attempt: attempt, status: "Reconnecting audio…")
    }

    mutating func sample(microphone: Bool, track: ObjectIdentifier?, packets: UInt64?,
                         stamp: Double? = nil, previous: PacketReading? = nil, stream: String? = nil,
                         now: ContinuousClock.Instant = .now) {
        monitoring = true
        progressed = false
        if paused {
            guard let stamp, stamp.isFinite, track != nil, packets != nil else {
                recoveryAdvance = nil
                previousCount = nil
                return
            }
            if let pauseStamp, stamp <= pauseStamp { return }
        }
        if track == nil || track != peerTrack || packets == nil || self.stream != stream {
            lastProgress = nil
            recoveryAdvance = nil
            previousCount = nil
            previousStamp = nil
            receivedPackets = 0
        }
        // A late subscriber may already have two SDK samples. Only seed the
        // first observation from a strictly older reading of this stream.
        if !paused, peerTrack == nil, previousCount == nil, track != nil, let previous, let stamp,
           previous.stamp.isFinite, previous.stamp < stamp, let packets, previous.count < packets {
            previousCount = previous.count
            previousStamp = previous.stamp
        }
        self.stream = stream
        peerTrack = track
        let fresh = previousStamp.map { previous in stamp.map { $0 > previous } ?? false } ?? true
        if track != nil, let packets, fresh {
            if let previousCount {
                if packets < previousCount {
                    lastProgress = nil
                    recoveryAdvance = nil
                }
                if packets > previousCount {
                    // A single burst of late RTP on the old publication must
                    // not restore a parked mic. Require two separate advances
                    // on one stream. WebRTC report timestamps are microseconds.
                    if paused, let stamp {
                        if let first = recoveryAdvance, stamp - first <= 2_000_000 {
                            progressed = stamp - first >= 100_000
                        } else {
                            recoveryAdvance = stamp
                        }
                    } else {
                        progressed = true
                    }
                    if progressed { lastProgress = now }
                }
            }
            previousStamp = stamp
            previousCount = packets
            receivedPackets = packets
        }
        microphonePublished = microphone
        // The display and the microphone guard use the same interval.
        let receiving = lastProgress.map { $0.duration(to: now) < Self.stallLimit } ?? false
        if paused {
            microphonePublished = false
            isLive = false
            return
        }
        activation = nil
        isLive = microphone && receiving
        if isLive {
            status = "Live · mic on, receiving audio"
        } else if !microphone {
            status = receiving ? "Receiving · mic unavailable" : "Microphone unavailable"
        } else {
            status = track == nil ? "Mic on · waiting for peer audio" : "Mic on · waiting for packets"
        }
    }
}

struct PacketReading {
    let count: UInt64
    let stamp: Double
}

enum AudioRoomSample {
    case connected(microphone: Bool, track: ObjectIdentifier?, packets: UInt64?, stamp: Double? = nil,
                   previous: PacketReading? = nil, stream: String? = nil)
    case reconnecting, disconnected
}

@MainActor
protocol AudioRoom: AnyObject {
    func permission() async -> Bool
    func connect(_ credentials: AudioAccess) async throws
    var peerPresent: Bool { get }
    func pauseInput() async throws
    func prepareResume() async throws
    func blockTransmission() async -> Bool
    func publish() async throws
    var sample: AudioRoomSample { get }
    var signals: RoomSignals { get }
    func suspendCapture() async
    func disconnect() async -> Bool
}

// The SDK's audio device is shared. Serialize its synchronous switches off the
// main actor, including a stop that arrives while input is being enabled.
private actor CallAudioEngine {
    static let shared = CallAudioEngine()

    func prepare() {
        LiveKitSDK.prepare()
        AudioManager.prepare()
    }

    func checkParked() throws {
        try Task.checkCancellation()
        guard !AudioManager.shared.engineAvailability.isInputAvailable else { throw AudioDisconnected() }
    }

    func enable() throws {
        try Task.checkCancellation()
        let manager = AudioManager.shared
        if !manager.engineAvailability.isInputAvailable || !manager.engineAvailability.isOutputAvailable {
            try manager.setEngineAvailability(.default)
        }
    }

    func pause() throws {
        try Task.checkCancellation()
        let manager = AudioManager.shared
        // Park the whole audio device. Switching back to duplex while
        // playout is running can fail on rejoin. RTP statistics continue
        // at the transport layer and gate the return to duplex.
        try manager.setEngineAvailability(.none)
        guard !manager.engineAvailability.isInputAvailable else { throw AudioDisconnected() }
    }

    @discardableResult
    func suspend() -> (accepted: Bool, began: ContinuousClock.Instant, ended: ContinuousClock.Instant) {
        let began = ContinuousClock.now
        // Disconnect and verify again after any in-flight publication settles.
        do {
            let manager = AudioManager.shared
            if manager.engineAvailability.isInputAvailable || manager.engineAvailability.isOutputAvailable {
                try manager.setEngineAvailability(.none)
            }
            return (!manager.engineAvailability.isInputAvailable, began, .now)
        } catch {
            return (false, began, .now)
        }
    }

    func confirmStopped() -> Bool {
        let manager = AudioManager.shared
        do {
            if manager.engineAvailability.isInputAvailable || manager.engineAvailability.isOutputAvailable {
                try manager.setEngineAvailability(.none)
            }
            try manager.stopLocalRecording()
            return !manager.engineAvailability.isInputAvailable && !manager.isEngineRunning
        } catch {
            return false
        }
    }
}

// Delegate callbacks only wake the owner. Re-read the current SDK state on
// the main actor, coalescing bursts and retaining a timer for missed updates.
nonisolated final class RoomSignals: NSObject, RoomDelegate, TrackDelegate, Sendable {
    let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func wake() { events.continuation.yield(()) }
    @MainActor private(set) var peerLinkDown = false
    @MainActor private(set) var pendingPause = false
    @MainActor func setLinkDown(_ down: Bool) {
        guard down != peerLinkDown else { return }
        peerLinkDown = down
        // A reconnect queued before the monitor runs cannot erase a loss.
        if down { pendingPause = true }
        wake()
    }
    @MainActor func tookPause() { pendingPause = false }

    func track(_ track: Track, didUpdateIsMuted isMuted: Bool, shouldSendSignal: Bool) { wake() }

    func track(_ track: Track, didUpdateStatistics: TrackStatistics, simulcastStatistics: [VideoCodec: TrackStatistics]) {
        wake()
    }

    func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState, from oldConnectionState: ConnectionState) {
        wake()
    }
    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) { wake() }
    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) { wake() }
    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) { wake() }
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        wake()
    }
}

#if DEBUG || SC_CAPTURE
// Compare only consecutive snapshots in the same capture. Keep a heartbeat
// when statistics are unavailable, and every new SDK timestamp even in silence.
struct SampleFilter<Value: Equatable> {
    private var previous: Value?
    private var epoch: String?
    private var saved: ContinuousClock.Instant?
    mutating func accepts(_ value: Value, epoch: String, now: ContinuousClock.Instant = .now) -> Bool {
        if self.epoch == epoch, previous == value, let saved, saved.duration(to: now) < .seconds(2) { return false }
        self.epoch = epoch
        previous = value
        saved = now
        return true
    }
}

private struct StreamReading: Equatable {
    let track: Int?
    let streams: Int
    let packets: UInt64?
    let stamp: Double?
}

private struct RoomReading: Equatable {
    let track: ObjectIdentifier?
    let packets: UInt64?
    let stamp: Double?
    let live: Bool
    let mic: Bool
    let paused: Bool
}

private extension Duration {
    var engineMilliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
#endif

private final class LiveKitAudioRoom: AudioRoom {
    let signals = RoomSignals()
    private let room: Room

    init() {
        room = Room(delegate: signals, roomOptions: RoomOptions(reportRemoteTrackStatistics: true))
    }
    private weak var observed: Track?
    private var requestedInput = false
    private var parked = false
    private var probe: Task<Void, Never>?
    private var latest: TrackStatistics?
    private var cachedStream: (id: String, ssrc: UInt?, key: String)?
    private var proofComplete = false
    func receivedProof() {
        proofComplete = true
        probe?.cancel()
        probe = nil
    }

    // Only poll the actual receiver during startup and recovery. Never
    // advance the cached timestamp by re-reading the same SDK snapshot.
    private func observe(_ track: Track?) {
        if track === observed, track != nil { return }
        probe?.cancel()
        probe = nil
        latest = nil
        proofComplete = false
        cachedStream = nil
        observed?.remove(delegate: signals)
        observed = track
        track?.add(delegate: signals)
        guard let audio = track as? RemoteAudioTrack else { return }
        probe = Task { [weak self, weak audio] in
            var delay = 160
            var seenStamp: Double?
            var previous: UInt64?
            for _ in 0..<16 {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let audio, let self, self.observed === audio, !self.proofComplete,
                      !self.signals.peerLinkDown, !Task.isCancelled else { return }
                // Use the SDK's ordinary fresh reading first. Probe only if it
                // hasn't advanced. Back off on missing/stationary counters.
                if let sdk = audio.statistics?.inboundRtpStream.first,
                   sdk.timestamp.isFinite, sdk.timestamp > (seenStamp ?? 0), sdk.packetsReceived != nil {
                    seenStamp = sdk.timestamp
                    previous = sdk.packetsReceived
                    self.signals.wake()
                    delay = 160
                    continue
                }
                guard let stats = await audio.currentInboundStatistics(), !Task.isCancelled,
                      self.observed === audio, !self.proofComplete, !self.signals.peerLinkDown,
                      stats.inboundRtpStream.count == 1,
                      let stream = stats.inboundRtpStream.first, stream.timestamp.isFinite,
                      let count = stream.packetsReceived else {
                    delay = min(delay * 2, 640)
                    continue
                }
                if let seenStamp, stream.timestamp <= seenStamp { continue }
                delay = previous == count ? min(delay * 2, 640) : 160
                previous = count
                seenStamp = stream.timestamp
                self.latest = stats
                // The monitor, not the probe, decides when proof is sufficient.
                self.signals.wake()
            }
        }
    }
    #if DEBUG || SC_CAPTURE
    // Weak identity prevents address reuse from joining unrelated track histories.
    private weak var incoming: Track?
    private weak var outgoing: Track?
    private var inputReadings = SampleFilter<StreamReading>()
    private var outputReadings = SampleFilter<StreamReading>()
    private var incomingNumber = 0
    private var outgoingNumber = 0
    #endif

    func permission() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
    }

    func connect(_ credentials: AudioAccess) async throws {
        try await room.connect(url: credentials.url, token: credentials.token,
                               connectOptions: ConnectOptions(reconnectAttempts: 2))
    }

    var peerPresent: Bool {
        room.connectionState == .connected && !room.remoteParticipants.isEmpty
    }

    func blockTransmission() async -> Bool {
        guard let mic = room.localParticipant.audioTracks.first(where: { $0.source == .microphone })
            as? LocalTrackPublication else { return !room.localParticipant.isMicrophoneEnabled() }
        do {
            try await mic.mute()
            return mic.isMuted && !room.localParticipant.isMicrophoneEnabled()
        } catch { return false }
    }

    func pauseInput() async throws {
        observe(nil)
        // Submit the sender disable first. Both calls can need WebRTC's
        // worker. Never await the sender before disabling device input.
        let muted = Task.immediate(priority: .userInitiated) { await self.blockTransmission() }
        do { try await CallAudioEngine.shared.pause() }
        catch { _ = await muted.value; throw error }
        guard await muted.value else { throw AudioDisconnected() }
        try Task.checkCancellation()
        parked = true
    }

    func prepareResume() async throws {
        // Read-only preflight while receiver statistics accumulate. Neither
        // the device nor the publication can be enabled by this operation.
        guard parked, !room.localParticipant.isMicrophoneEnabled(),
              AVAudioApplication.shared.recordPermission == .granted else { throw AudioDisconnected() }
        try await CallAudioEngine.shared.checkParked()
    }

    func publish() async throws {
        requestedInput = true
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.input, .started)
        #endif
        let restoring = parked ? observed : nil
        guard !signals.peerLinkDown, !signals.pendingPause,
              !parked || (peerPresent && restoring != nil) else { throw AudioDisconnected() }
        try await CallAudioEngine.shared.enable()
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.input, .success)
        #endif
        try Task.checkCancellation()
        do {
            guard !signals.peerLinkDown, !signals.pendingPause else { throw AudioDisconnected() }
            if parked {
                guard peerPresent, let restoring, room.remoteParticipants.values.flatMap(\.audioTracks)
                    .contains(where: { $0.source == .microphone && !$0.isMuted && $0.track === restoring })
                else { throw AudioDisconnected() }
            }
            try await room.localParticipant.setMicrophone(enabled: true)
            parked = false
        } catch {
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.input, .failure)
            #endif
            throw error
        }
    }

    var sample: AudioRoomSample {
        switch room.connectionState {
        case .connected:
            let track = room.remoteParticipants.values.lazy.flatMap(\.audioTracks)
                .first { $0.source == .microphone && !$0.isMuted && $0.track != nil }?.track
            observe(track)
            var inbound = track?.statistics?.inboundRtpStream ?? []
            if let fast = latest?.inboundRtpStream.first {
                if inbound.isEmpty || (inbound.count == 1 && fast.timestamp > inbound[0].timestamp) {
                    inbound = [fast]
                } else { latest = nil }
            }
            let streamKey: String?
            let stamp: Double?
            let packets: UInt64?
            if inbound.count == 1, let entry = inbound.first, entry.timestamp.isFinite {
                if cachedStream?.id != entry.id || cachedStream?.ssrc != entry.ssrc {
                    cachedStream = (entry.id, entry.ssrc, entry.id + "/" + String(describing: entry.ssrc))
                }
                streamKey = cachedStream?.key
                stamp = entry.timestamp
                packets = entry.packetsReceived
            } else {
                // Never infer progress by combining separate RTP streams.
                streamKey = nil
                stamp = nil
                packets = nil
            }
            #if DEBUG || SC_CAPTURE
            if let log = Diagnostics.current, !log.closing {
                if track !== incoming { incomingNumber += 1; incoming = track }
                let rx = StreamReading(track: track == nil ? nil : incomingNumber, streams: inbound.count,
                                       packets: packets, stamp: stamp)
                if inputReadings.accepts(rx, epoch: log.epoch) {
                    log.record(.incoming) {
                        $0.track = rx.track
                        $0.streams = rx.streams
                        $0.packets = rx.packets
                        $0.sampleUs = rx.stamp
                    }
                }
                let local = room.localParticipant.audioTracks.first { $0.source == .microphone }?.track
                if local !== outgoing { outgoingNumber += 1; outgoing = local }
                let outbound = local?.statistics?.outboundRtpStream ?? []
                let sent = outbound.compactMap(\.packetsSent)
                let tx = StreamReading(track: local == nil ? nil : outgoingNumber, streams: outbound.count,
                    packets: sent.isEmpty || sent.count != outbound.count ? nil : sent.reduce(0, &+),
                    stamp: outbound.map(\.timestamp).filter(\.isFinite).min())
                if outputReadings.accepts(tx, epoch: log.epoch) {
                    log.record(.outgoing) {
                        $0.track = tx.track
                        $0.streams = tx.streams
                        $0.packets = tx.packets
                        $0.sampleUs = tx.stamp
                    }
                }
            }
            #endif
            var previous: PacketReading?
            if inbound.count == 1, let stream = inbound.first, let prior = stream.previous,
               prior.id == stream.id, prior.ssrc == stream.ssrc, let count = prior.packetsReceived {
                previous = PacketReading(count: count, stamp: prior.timestamp)
            }
            return .connected(microphone: room.localParticipant.isMicrophoneEnabled(),
                              track: track.map(ObjectIdentifier.init),
                              packets: packets, stamp: stamp, previous: previous, stream: streamKey)
        case .reconnecting, .connecting: return .reconnecting
        case .disconnected, .disconnecting: return .disconnected
        @unknown default: return .disconnected
        }
    }

    func suspendCapture() async {
        observe(nil)
        guard requestedInput else { return }
        #if DEBUG || SC_CAPTURE
        let queued = ContinuousClock.now
        let result = await CallAudioEngine.shared.suspend()
        Diagnostics.current?.record(.engineWait) { $0.durationMs = queued.duration(to: result.began).engineMilliseconds }
        Diagnostics.current?.record(.engineSwitch) { $0.durationMs = result.began.duration(to: result.ended).engineMilliseconds }
        Diagnostics.current?.record(.input, result.accepted ? .cleared : .failure)
        #else
        await CallAudioEngine.shared.suspend()
        #endif
    }

    func disconnect() async -> Bool {
        await room.disconnect()
        guard requestedInput else { return true }
        let stopped = await CallAudioEngine.shared.confirmStopped()
        #if DEBUG || SC_CAPTURE
        if let log = Diagnostics.current {
            let published = room.localParticipant.isMicrophoneEnabled()
            log.record(.engine, stopped ? .confirmed : .unconfirmed) {
                $0.mic = published
                $0.running = AudioManager.shared.isEngineRunning
                $0.input = AudioManager.shared.engineAvailability.isInputAvailable
            }
            return stopped && !published
        }
        #endif
        return stopped && !room.localParticipant.isMicrophoneEnabled()
    }
}

enum MicrophoneStop: String {
    case stopping = "Stopping microphone…"
    case unconfirmed = "Microphone stop unconfirmed"
}

@MainActor
protocol CallAudioClient: AnyObject {
    var stopState: MicrophoneStop? { get }
    func stop()
    var activity: AudioActivity? { get }
    var establishedCallID: String? { get }
    #if DEBUG || SC_DEVELOPER_UI
    var trace: ((AudioAttempt, String, CallActivityStep?) -> Void)? { get set }
    #endif

    func join(attempt: AudioAttempt, beforePublish: @escaping @MainActor () async throws -> Void,
              access: @escaping @MainActor () async throws -> AudioAccess) async
}

@Observable
final class CallAudio: CallAudioClient {
    private(set) var activity: AudioActivity?
    private(set) var establishedCallID: String?
    private(set) var stopState: MicrophoneStop?
    private let makeRoom: @MainActor () -> any AudioRoom
    private var room: (any AudioRoom)?
    private var worker: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var owner = 0
    private var interrupted = false
    private var prepared = false

    // Warm the SDK's shared objects once while approvals are pending. This
    // doesn't create a room, request a token, enable input or start capture.
    func prepare() {
        guard !prepared, room == nil, cleanup == nil else { return }
        prepared = true
        Task {
            #if DEBUG || SC_CAPTURE
            let logging = Diagnostics.current
            logging?.record(.prepare, .started)
            #endif
            await CallAudioEngine.shared.prepare()
            #if DEBUG || SC_CAPTURE
            logging?.record(.prepare, .success)
            #endif
        }
    }

    func peerLinkChanged(down: Bool, attempt: AudioAttempt) {
        guard activity?.attempt == attempt, cleanup == nil else { return }
        room?.signals.setLinkDown(down)
    }

    var checkDisconnect: ((AudioAttempt) async -> Bool)?
    var onMonitored: ((AudioAttempt) -> Void)?

    init(makeRoom: @escaping @MainActor () -> any AudioRoom = { LiveKitAudioRoom() }) {
        self.makeRoom = makeRoom
    }

    #if DEBUG || SC_DEVELOPER_UI
    var trace: ((AudioAttempt, String, CallActivityStep?) -> Void)?
    #endif
    #if DEBUG || SC_CAPTURE
    private var traceAttempt: AudioAttempt?
    private var mediaOperation: Int?
    private var mediaEpoch: String?
    private var didConnect = false

    private func record(_ detail: @autoclosure () -> String, step: CallActivityStep? = nil) {
        #if DEBUG || SC_DEVELOPER_UI
        if let traceAttempt { trace?(traceAttempt, detail(), step) }
        #endif
    }
    #endif

    func join(attempt: AudioAttempt, beforePublish: @escaping @MainActor () async throws -> Void,
              access: @escaping @MainActor () async throws -> AudioAccess) async {
        guard !Task.isCancelled else { return }
        stop()
        let generation = owner
        // Do not re-enable the shared engine while an old publication can finish.
        await cleanup?.value
        guard generation == owner, !Task.isCancelled else { return }
        guard stopState == nil else {
            activity = AudioActivity(attempt: attempt, status: "Audio paused. Try again.", canRetry: true)
            return
        }

        interrupted = false
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.roomInit, .started, call: attempt.callID)
        #endif
        let current = makeRoom()
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.roomInit, .success, call: attempt.callID)
        #endif
        room = current
        #if DEBUG || SC_CAPTURE
        traceAttempt = attempt
        mediaOperation = Diagnostics.operation
        mediaEpoch = Diagnostics.current?.epoch ?? "outside-capture"
        #endif
        activity = AudioActivity(attempt: attempt)
        let task = Task { await run(current, attempt: attempt, beforePublish: beforePublish, access: access) }
        worker = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor in
                if self.owner == generation { self.stop() }
            }
        }
        guard generation == owner else { return }
        tearDown()
        // Room closure can precede the other phone's hangup reaching /state.
        // Start stopping input first. Never restart a disconnected room automatically.
        guard interrupted, !Task.isCancelled else { return }
        let stillActive = await checkDisconnect?(attempt) ?? true
        guard generation == owner, stillActive, !Task.isCancelled else { return }
        activity = AudioActivity(attempt: attempt, status: "Audio disconnected. Try again.", canRetry: true)
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.failed, .interrupted, call: attempt.callID)
        record("Audio disconnected during an active call", step: .incomingAudio)
        #endif
    }

    func stop() {
        owner += 1
        // A failed stop can be retried independently. Keep an interrupted
        // attempt retryable without starting its microphone as a side effect.
        if activity?.canRetry != true { activity = nil }
        tearDown()
    }

    private func muteForStop(_ current: any AudioRoom) async {
        #if DEBUG || SC_CAPTURE
        let began = ContinuousClock.now
        Diagnostics.current?.record(.transmitCutoff, .started, call: traceAttempt?.callID)
        let muted = await current.blockTransmission()
        Diagnostics.current?.record(.transmitCutoff, muted ? .confirmed : .unconfirmed, call: traceAttempt?.callID) {
            $0.durationMs = began.duration(to: .now).engineMilliseconds
        }
        #else
        _ = await current.blockTransmission()
        #endif
    }

    private func tearDown() {
        guard cleanup == nil, let current = room else { return }
        let finishing = worker
        worker = nil
        finishing?.cancel()
        stopState = .stopping
        // This task owns the room even if SwiftUI cancels the join or the
        // approval service never responds. Block input before waiting on publish.
        cleanup = Task(priority: .userInitiated) {
            #if DEBUG || SC_CAPTURE
            let attempt = traceAttempt
            let stopped = await Diagnostics.$owningEpoch.withValue(mediaEpoch) {
                await Diagnostics.$operation.withValue(mediaOperation) {
                    Diagnostics.current?.record(.stopInput, .started, call: attempt?.callID)
                    let muted = Task.immediate(priority: .userInitiated) { await self.muteForStop(current) }
                    await current.suspendCapture()
                    Diagnostics.current?.record(.stopInput, .completedSuspension, call: attempt?.callID)
                    Diagnostics.current?.record(.suspend, .completedSuspension, call: attempt?.callID)
                    Diagnostics.current?.record(.worker, .waiting, call: attempt?.callID)
                    await finishing?.value
                    await muted.value
                    Diagnostics.current?.record(.worker, .ended, call: attempt?.callID)
                    Diagnostics.current?.record(.disconnect, .started, call: attempt?.callID)
                    let result = await current.disconnect()
                    Diagnostics.current?.record(.stopped, result ? .confirmed : .unconfirmed, call: attempt?.callID) {
                        $0.attempt = attempt?.retry
                    }
                    return result
                }
            }
            #else
            let muted = Task.immediate(priority: .userInitiated) { await self.muteForStop(current) }
            await current.suspendCapture()
            await finishing?.value
            await muted.value
            let stopped = await current.disconnect()
            #endif
            if stopped {
                room = nil
                #if DEBUG || SC_CAPTURE
                if didConnect { record("Audio disconnected") }
                didConnect = false
                traceAttempt = nil
                #endif
            }
            stopState = stopped ? nil : .unconfirmed
            cleanup = nil
        }
        #if DEBUG || SC_CAPTURE
        Diagnostics.$owningEpoch.withValue(mediaEpoch) {
            Diagnostics.current?.record(.cancel, .join, call: traceAttempt?.callID) {
                $0.attempt = traceAttempt?.retry
                $0.op = mediaOperation
            }
        }
        #endif
    }

    private func run(_ current: any AudioRoom, attempt: AudioAttempt,
                     beforePublish: @MainActor () async throws -> Void,
                     access: @MainActor () async throws -> AudioAccess) async {
        let started = ContinuousClock.now
        do {
            try Task.checkCancellation()
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.permission, .started, call: attempt.callID) { $0.attempt = attempt.retry }
            record("Checking microphone permission")
            #endif
            let microphoneAllowed = await current.permission()
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.permission, microphoneAllowed ? .success : .denied, call: attempt.callID)
            #endif
            try Task.checkCancellation()
            guard microphoneAllowed else {
                #if DEBUG || SC_CAPTURE
                record("Microphone permission denied", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone denied. Allow it in Settings.")
            }
            #if DEBUG || SC_CAPTURE
            record("Microphone permission granted")
            #endif
            activity?.status = "Connecting to audio…"
            let credentials = try await access()
            try Task.checkCancellation()
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.connect, .started, call: attempt.callID)
            record("Connecting to LiveKit")
            #endif
            try await current.connect(credentials)
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.connect, .success, call: attempt.callID)
            Diagnostics.current?.route()
            #endif
            try Task.checkCancellation()
            #if DEBUG || SC_CAPTURE
            didConnect = true
            record("LiveKit connected")
            #endif
            // After both approvals and local room connection, let LiveKit
            // negotiate publication concurrently on both phones. Waiting for
            // remote publication can start playout before input is configured.
            let joined = current.peerPresent
            try await beforePublish()
            try Task.checkCancellation()
            do {
                #if DEBUG || SC_CAPTURE
                Diagnostics.current?.record(.publish, .started, call: attempt.callID)
                #endif
                activity?.beginPublication()
                try await current.publish()
                #if DEBUG || SC_CAPTURE
                Diagnostics.current?.record(.publish, .success, call: attempt.callID)
                #endif
                try Task.checkCancellation()
                #if DEBUG || SC_CAPTURE
                record("Microphone published", step: .microphone)
                #endif
            } catch {
                #if DEBUG || SC_CAPTURE
                Diagnostics.current?.record(.publish, .failure, call: attempt.callID)
                #endif
                try Task.checkCancellation()
                #if DEBUG || SC_CAPTURE
                record("Microphone could not start", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone couldn’t start. Try audio again.")
            }
            try await monitor(current, attempt: attempt, started: started, joined: joined, beforePublish: beforePublish)
        } catch is AudioDisconnected {
            guard !Task.isCancelled else { return }
            interrupted = true
            activity = AudioActivity(attempt: attempt, status: "Checking call status…")
        } catch {
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(Task.isCancelled ? .discarded : .failed, Task.isCancelled ? .canceled : Diagnostics.error(error), call: attempt.callID)
            #endif
            guard !Task.isCancelled else { return }
            let message = (error as? AudioFailure)?.message ?? "Audio connection failed. Try again."
            activity = AudioActivity(attempt: attempt, status: message, canRetry: true)
            #if DEBUG || SC_CAPTURE
            if !(error is AudioFailure) { record("LiveKit connection failed", step: .incomingAudio) }
            #endif
        }
    }

    private func monitor(_ current: any AudioRoom, attempt: AudioAttempt, started: ContinuousClock.Instant,
                         joined: Bool, beforePublish: @MainActor () async throws -> Void) async throws {
        let signals = current.signals
        let initialPeerDeadline = ContinuousClock.now + .seconds(4)
        var deadline = initialPeerDeadline
        var timer: Task<Void, Never>?
        func arm(until limit: ContinuousClock.Instant) {
            timer?.cancel()
            deadline = limit
            timer = Task(priority: .userInitiated) {
                do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
                if !Task.isCancelled { signals.wake() }
            }
        }
        defer { timer?.cancel() }
        var sawParticipant = joined
        var progressAt: ContinuousClock.Instant?
        var readiness: Task<Void, Error>?
        defer { readiness?.cancel() }
        func pause(link: Bool = false, timeout: Bool = false) async throws {
            signals.tookPause()
            timer?.cancel()
            if activity?.paused == true {
                readiness?.cancel()
                readiness = nil
                activity?.pause()
                return
            }
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.pauseTrigger, link ? .interrupted : timeout ? .timeout : .absent, call: attempt.callID)
            Diagnostics.current?.record(.peerPause, .started, call: attempt.callID)
            #endif
            try await current.pauseInput()
            try Task.checkCancellation()
            progressAt = nil
            activity?.pause()
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.peerPause, .confirmed, call: attempt.callID) { $0.mic = false }
            #endif
        }
        #if DEBUG || SC_CAPTURE
        var reconnecting = false
        var sawPeerAudio = false
        var sawProgress = false
        var readings = SampleFilter<RoomReading>()
        #endif
        arm(until: initialPeerDeadline)
        // The dedicated deadline handles stalls. A slow fallback only covers
        // missed provider callbacks during startup or a parked connection.
        let fallback = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if self?.activity?.isLive != true { signals.wake() }
            }
        }
        defer { fallback.cancel() }
        signals.wake()
        for await _ in signals.events.stream {
            guard room === current else { return }
            try Task.checkCancellation()
            if signals.pendingPause || (signals.peerLinkDown && activity?.paused != true) {
                try await pause(link: true)
                continue
            }
            if activity?.paused != true && ContinuousClock.now >= deadline {
                try await pause(timeout: true)
                continue
            }
            switch current.sample {
            case .connected(let microphone, let track, let packets, let stamp, let previous, let stream):
                #if DEBUG || SC_CAPTURE
                if reconnecting {
                    Diagnostics.current?.record(.reconnect, .success, call: attempt.callID)
                    record("LiveKit reconnected", step: .incomingAudio)
                    reconnecting = false
                }
                #endif
                if signals.peerLinkDown {
                    // current.sample still records parked transmit counters.
                    continue
                }
                if current.peerPresent {
                    sawParticipant = true
                } else if sawParticipant || ContinuousClock.now >= initialPeerDeadline {
                    try await pause()
                    continue
                }
                if activity?.paused == true, track != nil, readiness == nil {
                    readiness = Task { try await current.prepareResume() }
                }
                let wasPublished = activity?.microphonePublished
                activity?.sample(microphone: microphone, track: track, packets: packets, stamp: stamp,
                                 previous: previous, stream: stream)
                // Never block the mic deadline or a pending pause on a network read.
                if wasPublished != true && activity?.microphonePublished == true {
                    onMonitored?(attempt)
                }
                if (packets ?? 0) > 0 && establishedCallID != attempt.callID { establishedCallID = attempt.callID }
                if activity?.progressed == true {
                    let observedAt = ContinuousClock.now
                    progressAt = observedAt
                    arm(until: observedAt + AudioActivity.stallLimit)
                    (current as? LiveKitAudioRoom)?.receivedProof()
                    if activity?.paused == true {
                        // Old counters cannot resume a muted publication. Require
                        // new progress and check foreground and grant again.
                        guard let preflight = readiness else { continue }
                        try await preflight.value
                        try await beforePublish()
                        try Task.checkCancellation()
                        guard !signals.peerLinkDown, !signals.pendingPause, current.peerPresent, room === current,
                              case .connected(_, let latestTrack, let latestCount, let latestStamp, _, let latestStream) = current.sample,
                              latestTrack == track, latestStream == stream, let latestCount, let packets,
                              latestCount >= packets, (latestStamp ?? 0) >= (stamp ?? 0),
                              let progressAt, progressAt.duration(to: .now) < .seconds(1)
                        else { throw AudioDisconnected() }
                        readiness = nil
                        activity?.beginPublication()
                        try await current.publish()
                        try Task.checkCancellation()
                        activity?.resume()
                        #if DEBUG || SC_CAPTURE
                        Diagnostics.current?.record(.peerResume, .confirmed, call: attempt.callID) { $0.mic = true }
                        #endif
                        signals.wake()
                    }
                }
                #if DEBUG || SC_CAPTURE
                let reading = RoomReading(track: track, packets: packets, stamp: stamp,
                    live: activity?.isLive == true, mic: microphone, paused: activity?.paused == true)
                if let log = Diagnostics.current, readings.accepts(reading, epoch: log.epoch) {
                    log.record(.sample, .connected, call: attempt.callID) {
                        $0.attempt = attempt.retry
                        $0.packets = packets
                        $0.sampleUs = stamp
                        $0.fresh = activity?.progressed
                        $0.live = activity?.isLive
                        // On recovery this reading predates publish(), even though
                        // the sample event follows peerResume. Wait for fresh mic evidence.
                        if activity?.activation == nil { $0.mic = microphone }
                    }
                }
                if !sawProgress && activity?.progressed == true {
                    sawProgress = true
                    Diagnostics.current?.record(.firstProgress, .confirmed, call: attempt.callID) {
                        $0.packets = packets
                        $0.sampleUs = stamp
                        $0.live = activity?.isLive
                    }
                }
                if !sawPeerAudio && (packets ?? 0) > 0 {
                    record("Received peer audio packets", step: .incomingAudio)
                    Diagnostics.current?.record(.firstPackets, .confirmed, call: attempt.callID) {
                        $0.packets = packets
                        $0.sampleUs = stamp
                    }
                    #if DEBUG || SC_DEVELOPER_UI
                    record("Audio startup to first observed peer packets · \(started.duration(to: .now).traceMilliseconds) ms")
                    #endif
                    sawPeerAudio = true
                }
                #endif
            case .reconnecting:
                #if DEBUG || SC_CAPTURE
                if !reconnecting {
                    Diagnostics.current?.record(.reconnect, .started, call: attempt.callID)
                    record("LiveKit reconnecting", step: .incomingAudio)
                    reconnecting = true
                }
                #endif
                try await pause()
            case .disconnected:
                #if DEBUG || SC_CAPTURE
                Diagnostics.current?.record(.disconnected, call: attempt.callID)
                #endif
                throw AudioDisconnected()
            }
        }
    }
}
