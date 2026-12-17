import AVFAudio
import Foundation
import LiveKit
import Observation

nonisolated struct AudioAccess: Decodable {
    let url: String
    let token: String
}

struct AudioFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Packet counters are cumulative. A pause can mean silence in a connected room.
struct AudioActivity {
    let attempt: AudioAttempt
    var status: String
    let canRetry: Bool
    private(set) var monitoring = false
    private(set) var microphonePublished = false
    private(set) var receivedPackets: UInt64 = 0
    private(set) var isLive = false
    private var peerTrack: ObjectIdentifier?
    private var lastProgress: ContinuousClock.Instant?

    init(attempt: AudioAttempt, status: String = "Checking microphone permission…", canRetry: Bool = false) {
        self.attempt = attempt
        self.status = status
        self.canRetry = canRetry
    }

    mutating func reconnect() {
        self = AudioActivity(attempt: attempt, status: "Reconnecting audio…")
    }

    mutating func sample(microphone: Bool, track: ObjectIdentifier?, packets: UInt64,
                         now: ContinuousClock.Instant = .now) {
        monitoring = true
        if track == nil || track != peerTrack || packets < receivedPackets {
            lastProgress = nil
        } else if packets > receivedPackets {
            lastProgress = now
        }
        peerTrack = track
        receivedPackets = track == nil ? 0 : packets
        microphonePublished = microphone
        // Allow several one-second SDK statistics intervals before aging out.
        let receiving = lastProgress.map { $0.duration(to: now) < .seconds(4) } ?? false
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

enum AudioRoomSample {
    case connected(microphone: Bool, track: ObjectIdentifier?, packets: UInt64)
    case reconnecting, disconnected
}

@MainActor
protocol AudioRoom: AnyObject {
    func permission() async -> Bool
    func connect(_ credentials: AudioAccess) async throws
    func publish() async throws
    var sample: AudioRoomSample { get }
    func suspendCapture() async
    func disconnect() async -> Bool
}

// The SDK's audio device is shared. Serialize its synchronous switches off the
// main actor, including a stop that arrives while input is being enabled.
private actor CallAudioEngine {
    static let shared = CallAudioEngine()

    func enable() throws {
        try Task.checkCancellation()
        try AudioManager.shared.setEngineAvailability(.default)
    }

    func suspend() {
        // Disconnect and verify again after any in-flight publication settles.
        try? AudioManager.shared.setEngineAvailability(.none)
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

private final class LiveKitAudioRoom: AudioRoom {
    private let room = Room(roomOptions: RoomOptions(reportRemoteTrackStatistics: true))
    private var requestedInput = false

    func permission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func connect(_ credentials: AudioAccess) async throws {
        try await room.connect(url: credentials.url, token: credentials.token,
                               connectOptions: ConnectOptions(reconnectAttempts: 2))
    }

    func publish() async throws {
        requestedInput = true
        try await CallAudioEngine.shared.enable()
        try Task.checkCancellation()
        try await room.localParticipant.setMicrophone(enabled: true)
    }

    var sample: AudioRoomSample {
        switch room.connectionState {
        case .connected:
            let track = room.remoteParticipants.values.flatMap(\.audioTracks)
                .first { $0.source == .microphone && !$0.isMuted && $0.track != nil }?.track
            let inbound = track?.statistics?.inboundRtpStream ?? []
            return .connected(microphone: room.localParticipant.isMicrophoneEnabled(),
                              track: track.map(ObjectIdentifier.init),
                              packets: inbound.compactMap(\.packetsReceived).reduce(0, +))
        case .reconnecting, .connecting: return .reconnecting
        case .disconnected, .disconnecting: return .disconnected
        @unknown default: return .disconnected
        }
    }

    func suspendCapture() async {
        if requestedInput { await CallAudioEngine.shared.suspend() }
    }

    func disconnect() async -> Bool {
        await room.disconnect()
        guard requestedInput else { return true }
        let stopped = await CallAudioEngine.shared.confirmStopped()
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

    init(makeRoom: @escaping @MainActor () -> any AudioRoom = { LiveKitAudioRoom() }) {
        self.makeRoom = makeRoom
    }

    #if DEBUG
    var trace: ((AudioAttempt, String, CallActivityStep?) -> Void)?
    private var traceAttempt: AudioAttempt?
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

        let current = makeRoom()
        room = current
        #if DEBUG
        traceAttempt = attempt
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
        if generation == owner { tearDown() }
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
            await current.suspendCapture()
            await finishing?.value
            let stopped = await current.disconnect()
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
    }

    private func run(_ current: any AudioRoom, attempt: AudioAttempt,
                     beforePublish: @MainActor () async throws -> Void,
                     access: @MainActor () async throws -> AudioAccess) async {
        let started = ContinuousClock.now
        do {
            try Task.checkCancellation()
            #if DEBUG
            record("Checking microphone permission")
            #endif
            let microphoneAllowed = await current.permission()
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
            record("Connecting to LiveKit")
            #endif
            try await current.connect(credentials)
            try Task.checkCancellation()
            #if DEBUG
            didConnect = true
            record("LiveKit connected")
            #endif
            try await beforePublish()
            try Task.checkCancellation()
            do {
                try await current.publish()
                try Task.checkCancellation()
                #if DEBUG
                record("Microphone published", step: .microphone)
                #endif
            } catch {
                try Task.checkCancellation()
                #if DEBUG
                record("Microphone could not start", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone couldn’t start. Try audio again.")
            }
            try await monitor(current, attempt: attempt, started: started)
        } catch {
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
        #endif
        while room === current {
            try Task.checkCancellation()
            switch current.sample {
            case .connected(let microphone, let track, let packets):
                #if DEBUG
                if reconnecting {
                    record("LiveKit reconnected", step: .incomingAudio)
                    reconnecting = false
                }
                #endif
                activity?.sample(microphone: microphone, track: track, packets: packets)
                if packets > 0 && establishedCallID != attempt.callID { establishedCallID = attempt.callID }
                #if DEBUG
                if !sawPeerAudio && packets > 0 {
                    record("Received peer audio packets", step: .incomingAudio)
                    record("Audio startup to first observed peer packets · \(started.duration(to: .now).traceMilliseconds) ms")
                    sawPeerAudio = true
                }
                #endif
            case .reconnecting:
                #if DEBUG
                if !reconnecting {
                    record("LiveKit reconnecting", step: .incomingAudio)
                    reconnecting = true
                }
                #endif
                activity?.reconnect()
            case .disconnected:
                #if DEBUG
                record("LiveKit connection lost", step: .incomingAudio)
                #endif
                throw AudioFailure(message: "Audio disconnected. Try again.")
            }
            try await Task.sleep(for: .milliseconds(450))
        }
    }
}
