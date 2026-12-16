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

@MainActor
protocol CallAudioClient: AnyObject {
    var activity: AudioActivity? { get }
    var establishedCallID: String? { get }
    #if DEBUG
    var trace: ((String, CallActivityStep?) -> Void)? { get set }
    #endif

    func join(attempt: AudioAttempt, access: @MainActor () async throws -> AudioAccess) async
}

@Observable
final class CallAudio: CallAudioClient {
    private(set) var activity: AudioActivity?
    private(set) var establishedCallID: String?
    private var room: Room?
    #if DEBUG
    var trace: ((String, CallActivityStep?) -> Void)?

    private func record(_ detail: String, step: CallActivityStep? = nil) {
        trace?(detail, step)
    }
    #endif

    func join(attempt: AudioAttempt, access: @MainActor () async throws -> AudioAccess) async {
        let started = ContinuousClock.now
        let previousRoom = room
        let current = Room(roomOptions: RoomOptions(reportRemoteTrackStatistics: true))
        room = current
        activity = AudioActivity(attempt: attempt)
        await previousRoom?.disconnect()
        #if DEBUG
        var connected = false
        #endif
        do {
            try Task.checkCancellation()
            #if DEBUG
            record("Checking microphone permission")
            #endif
            let microphoneAllowed = await AVAudioApplication.requestRecordPermission()
            try Task.checkCancellation()
            guard microphoneAllowed else {
                #if DEBUG
                record("Microphone permission denied", step: .microphone)
                #endif
                throw AudioFailure(message: "Microphone denied. Allow it in Settings.")
            }
            guard room === current else { throw CancellationError() }
            #if DEBUG
            record("Microphone permission granted")
            #endif
            activity?.status = "Connecting to audio…"
            let credentials = try await access()
            try Task.checkCancellation()
            #if DEBUG
            record("Connecting to LiveKit")
            #endif
            try await current.connect(
                url: credentials.url, token: credentials.token,
                connectOptions: ConnectOptions(reconnectAttempts: 2)
            )
            #if DEBUG
            connected = true
            if !Task.isCancelled { record("LiveKit connected") }
            #endif
            try Task.checkCancellation()
            do {
                try await current.localParticipant.setMicrophone(enabled: true)
                #if DEBUG
                if !Task.isCancelled { record("Microphone published", step: .microphone) }
                #endif
            } catch {
                #if DEBUG
                if !Task.isCancelled { record("Microphone could not start", step: .microphone) }
                #endif
                throw AudioFailure(message: "Microphone couldn’t start. Try audio again.")
            }
            try await monitor(current, attempt: attempt, started: started)
        } catch {
            if !Task.isCancelled && room === current {
                activity = AudioActivity(attempt: attempt,
                                         status: (error as? AudioFailure)?.message ?? "Audio connection failed. Try again.",
                                         canRetry: true)
                #if DEBUG
                if !(error is AudioFailure) { record("LiveKit connection failed", step: .incomingAudio) }
                #endif
            }
        }

        if room === current && Task.isCancelled { activity = nil }
        // SwiftUI cancels the task when the call ends. Disconnect in a fresh task
        // so LiveKit can finish cleanup even when the call task is already canceled.
        await Task { await current.disconnect() }.value
        #if DEBUG
        if connected { record("Audio disconnected") }
        #endif
        if room === current { room = nil }
    }

    private func monitor(_ current: Room, attempt: AudioAttempt, started: ContinuousClock.Instant) async throws {
        #if DEBUG
        var reconnecting = false
        var sawPeerAudio = false
        #endif
        while room === current {
            try Task.checkCancellation()
            switch current.connectionState {
            case .connected:
                #if DEBUG
                if reconnecting {
                    record("LiveKit reconnected", step: .incomingAudio)
                    reconnecting = false
                }
                #endif
                let peerAudio = current.remoteParticipants.values
                    .flatMap(\.audioTracks)
                    .first { $0.source == .microphone && !$0.isMuted && $0.track != nil }
                let track = peerAudio?.track
                let inbound = track?.statistics?.inboundRtpStream ?? []
                let packets = inbound.compactMap(\.packetsReceived).reduce(0, +)
                activity?.sample(microphone: current.localParticipant.isMicrophoneEnabled(),
                                 track: track.map(ObjectIdentifier.init), packets: packets)
                if packets > 0 && establishedCallID != attempt.callID { establishedCallID = attempt.callID }
                #if DEBUG
                if !sawPeerAudio && packets > 0 {
                    record("Received peer audio packets", step: .incomingAudio)
                    record("Audio startup to first observed peer packets · \(started.duration(to: .now).traceMilliseconds) ms")
                    sawPeerAudio = true
                }
                #endif
            case .reconnecting, .connecting:
                #if DEBUG
                if !reconnecting {
                    record("LiveKit reconnecting", step: .incomingAudio)
                    reconnecting = true
                }
                #endif
                activity?.reconnect()
            case .disconnected, .disconnecting:
                #if DEBUG
                record("LiveKit connection lost", step: .incomingAudio)
                #endif
                throw AudioFailure(message: "Audio disconnected. Try again.")
            @unknown default:
                #if DEBUG
                record("LiveKit reported an unknown connection state", step: .incomingAudio)
                #endif
                throw AudioFailure(message: "Audio connection failed. Try again.")
            }
            try await Task.sleep(for: .milliseconds(450))
        }
    }
}
