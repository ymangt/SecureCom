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
    case connected(microphone: Bool, track: ObjectIdentifier?, packets: UInt64?, stamp: Double? = nil)
    case reconnecting, disconnected
}

@MainActor
protocol AudioRoom: AnyObject {
    func permission() async -> Bool
    func connect(_ credentials: AudioAccess) async throws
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

    func enable() throws {
        try Task.checkCancellation()
        try AudioManager.shared.setEngineAvailability(.default)
    }

    @discardableResult
    func suspend() -> Bool {
        // Disconnect and verify again after any in-flight publication settles.
        do {
            try AudioManager.shared.setEngineAvailability(.none)
            return true
        } catch {
            return false
        }
    }

    func confirmStopped() -> Bool {
        let manager = AudioManager.shared
        do {
            try manager.setEngineAvailability(.none)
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
    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        wake()
    }
}

private final class LiveKitAudioRoom: AudioRoom {
    let signals = RoomSignals()
    private let room: Room

    init() {
        room = Room(delegate: signals, roomOptions: RoomOptions(reportRemoteTrackStatistics: true))
    }
    private weak var observed: Track?
    private var requestedInput = false
    #if DEBUG
    // Weak identity prevents address reuse from joining unrelated track histories.
    private weak var incoming: Track?
    private weak var outgoing: Track?
    private var incomingNumber = 0
    private var outgoingNumber = 0
    #endif

    func permission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func connect(_ credentials: AudioAccess) async throws {
        try await room.connect(url: credentials.url, token: credentials.token,
                               connectOptions: ConnectOptions(reconnectAttempts: 2))
    }

    func publish() async throws {
        requestedInput = true
        #if DEBUG
        Diagnostics.current?.record(.input, .started)
        #endif
        try await CallAudioEngine.shared.enable()
        #if DEBUG
        Diagnostics.current?.record(.input, .success)
        #endif
        try Task.checkCancellation()
        try await room.localParticipant.setMicrophone(enabled: true)
    }

    var sample: AudioRoomSample {
        switch room.connectionState {
        case .connected:
            let track = room.remoteParticipants.values.flatMap(\.audioTracks)
                .first { $0.source == .microphone && !$0.isMuted && $0.track != nil }?.track
            if track !== observed {
                observed?.remove(delegate: signals)
                observed = track
                track?.add(delegate: signals)
            }
            let inbound = track?.statistics?.inboundRtpStream ?? []
            let counts = inbound.compactMap(\.packetsReceived)
            let stamp = inbound.map(\.timestamp).filter(\.isFinite).min()
            let packets = counts.isEmpty || counts.count != inbound.count || stamp == nil ? nil : counts.reduce(0, &+)
            #if DEBUG
            if let log = Diagnostics.current, !log.closing {
                if track !== incoming { incomingNumber += 1; incoming = track }
                log.record(.incoming) {
                    $0.track = track == nil ? nil : incomingNumber
                    $0.streams = inbound.count
                    $0.packets = packets
                    $0.sampleUs = stamp
                }
                let local = room.localParticipant.audioTracks.first { $0.source == .microphone }?.track
                if local !== outgoing { outgoingNumber += 1; outgoing = local }
                let outbound = local?.statistics?.outboundRtpStream ?? []
                log.record(.outgoing) {
                    $0.track = local == nil ? nil : outgoingNumber
                    $0.streams = outbound.count
                    let counts = outbound.compactMap(\.packetsSent)
                    $0.packets = counts.isEmpty || counts.count != outbound.count ? nil : counts.reduce(0, &+)
                    $0.sampleUs = outbound.map(\.timestamp).filter(\.isFinite).min()
                }
            }
            #endif
            return .connected(microphone: room.localParticipant.isMicrophoneEnabled(),
                              track: track.map(ObjectIdentifier.init),
                              packets: packets, stamp: stamp)
        case .reconnecting, .connecting: return .reconnecting
        case .disconnected, .disconnecting: return .disconnected
        @unknown default: return .disconnected
        }
    }

    func suspendCapture() async {
        guard requestedInput else { return }
        #if DEBUG
        let accepted = await CallAudioEngine.shared.suspend()
        Diagnostics.current?.record(.input, accepted ? .cleared : .failure)
        #else
        await CallAudioEngine.shared.suspend()
        #endif
    }

    func disconnect() async -> Bool {
        await room.disconnect()
        guard requestedInput else { return true }
        let stopped = await CallAudioEngine.shared.confirmStopped()
        #if DEBUG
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
    #if DEBUG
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
            #if DEBUG
            let logging = Diagnostics.current
            logging?.record(.prepare, .started)
            #endif
            await CallAudioEngine.shared.prepare()
            #if DEBUG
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

    #if DEBUG
    var trace: ((AudioAttempt, String, CallActivityStep?) -> Void)?
    private var traceAttempt: AudioAttempt?
    private var mediaOperation: Int?
    private var mediaEpoch: String?
    private var didConnect = false

    private func record(_ detail: String, step: CallActivityStep? = nil) {
        if let traceAttempt { trace?(traceAttempt, detail, step) }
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
        #if DEBUG
        Diagnostics.current?.record(.roomInit, .started, call: attempt.callID)
        #endif
        let current = makeRoom()
        #if DEBUG
        Diagnostics.current?.record(.roomInit, .success, call: attempt.callID)
        #endif
        room = current
        #if DEBUG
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
        #if DEBUG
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

    private func tearDown() {
        guard cleanup == nil, let current = room else { return }
        let finishing = worker
        worker = nil
        finishing?.cancel()
        stopState = .stopping
        // This task owns the room even if SwiftUI cancels the join or the
        // approval service never responds. Block input before waiting on publish.
        cleanup = Task {
            #if DEBUG
            let attempt = traceAttempt
            let stopped = await Diagnostics.$owningEpoch.withValue(mediaEpoch) {
                await Diagnostics.$operation.withValue(mediaOperation) {
                    Diagnostics.current?.record(.stopInput, .started, call: attempt?.callID)
                    await current.suspendCapture()
                    Diagnostics.current?.record(.stopInput, .completedSuspension, call: attempt?.callID)
                    Diagnostics.current?.record(.suspend, .completedSuspension, call: attempt?.callID)
                    Diagnostics.current?.record(.worker, .waiting, call: attempt?.callID)
                    await finishing?.value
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
            await current.suspendCapture()
            await finishing?.value
            let stopped = await current.disconnect()
            #endif
            if stopped {
                room = nil
                #if DEBUG
                if didConnect { record("Audio disconnected") }
                didConnect = false
                traceAttempt = nil
                #endif
            }
            stopState = stopped ? nil : .unconfirmed
            cleanup = nil
        }
        #if DEBUG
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
            #if DEBUG
            Diagnostics.current?.record(.permission, .started, call: attempt.callID) { $0.attempt = attempt.retry }
            record("Checking microphone permission")
            #endif
            let microphoneAllowed = await current.permission()
            #if DEBUG
            Diagnostics.current?.record(.permission, microphoneAllowed ? .success : .denied, call: attempt.callID)
            #endif
            try Task.checkCancellation()
            guard microphoneAllowed else {
                #if DEBUG
                record("Microphone permission denied", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone denied. Allow it in Settings.")
            }
            #if DEBUG
            record("Microphone permission granted")
            #endif
            activity?.status = "Connecting to audio…"
            let credentials = try await access()
            try Task.checkCancellation()
            #if DEBUG
            Diagnostics.current?.record(.connect, .started, call: attempt.callID)
            record("Connecting to LiveKit")
            #endif
            try await current.connect(credentials)
            #if DEBUG
            Diagnostics.current?.record(.connect, .success, call: attempt.callID)
            Diagnostics.current?.route()
            #endif
            try Task.checkCancellation()
            #if DEBUG
            didConnect = true
            record("LiveKit connected")
            #endif
            try await beforePublish()
            try Task.checkCancellation()
            do {
                #if DEBUG
                Diagnostics.current?.record(.publish, .started, call: attempt.callID)
                #endif
                try await current.publish()
                #if DEBUG
                Diagnostics.current?.record(.publish, .success, call: attempt.callID)
                #endif
                try Task.checkCancellation()
                #if DEBUG
                record("Microphone published", step: .microphone)
                #endif
            } catch {
                #if DEBUG
                Diagnostics.current?.record(.publish, .failure, call: attempt.callID)
                #endif
                try Task.checkCancellation()
                #if DEBUG
                record("Microphone could not start", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone couldn’t start. Try audio again.")
            }
            try await monitor(current, attempt: attempt, started: started)
        } catch is AudioDisconnected {
            guard !Task.isCancelled else { return }
            interrupted = true
            activity = AudioActivity(attempt: attempt, status: "Checking call status…")
        } catch {
            #if DEBUG
            Diagnostics.current?.record(Task.isCancelled ? .discarded : .failed, Task.isCancelled ? .canceled : Diagnostics.error(error), call: attempt.callID)
            #endif
            guard !Task.isCancelled else { return }
            let message = (error as? AudioFailure)?.message ?? "Audio connection failed. Try again."
            activity = AudioActivity(attempt: attempt, status: message, canRetry: true)
            #if DEBUG
            if !(error is AudioFailure) { record("LiveKit connection failed", step: .incomingAudio) }
            #endif
        }
    }

    private func monitor(_ current: any AudioRoom, attempt: AudioAttempt, started: ContinuousClock.Instant) async throws {
        #if DEBUG
        var reconnecting = false
        var sawPeerAudio = false
        var sawProgress = false
        #endif
        let signals = current.signals
        let timer = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(450))
                signals.wake()
            }
        }
        defer { timer.cancel() }
        signals.wake()
        for await _ in signals.events.stream {
            guard room === current else { return }
            try Task.checkCancellation()
            switch current.sample {
            case .connected(let microphone, let track, let packets, let stamp):
                #if DEBUG
                if reconnecting {
                    Diagnostics.current?.record(.reconnect, .success, call: attempt.callID)
                    record("LiveKit reconnected", step: .incomingAudio)
                    reconnecting = false
                }
                #endif
                activity?.sample(microphone: microphone, track: track, packets: packets, stamp: stamp)
                if (packets ?? 0) > 0 && establishedCallID != attempt.callID { establishedCallID = attempt.callID }
                #if DEBUG
                Diagnostics.current?.record(.sample, .connected, call: attempt.callID) {
                    $0.attempt = attempt.retry
                    $0.packets = packets
                    $0.sampleUs = stamp
                    $0.fresh = activity?.progressed
                    $0.live = activity?.isLive
                    $0.mic = microphone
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
                    record("Audio startup to first observed peer packets · \(started.duration(to: .now).traceMilliseconds) ms")
                    sawPeerAudio = true
                }
                #endif
            case .reconnecting:
                #if DEBUG
                if !reconnecting {
                    Diagnostics.current?.record(.reconnect, .started, call: attempt.callID)
                    record("LiveKit reconnecting", step: .incomingAudio)
                    reconnecting = true
                }
                #endif
                activity?.reconnect()
            case .disconnected:
                #if DEBUG
                Diagnostics.current?.record(.disconnected, call: attempt.callID)
                #endif
                throw AudioDisconnected()
            }
        }
    }
}
