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

@MainActor
protocol CallAudioClient: AnyObject {
    var status: String { get }
    var canRetry: Bool { get }
    var receivedPackets: UInt64 { get }
    var connectedCallID: String? { get }
    #if DEBUG
    var trace: ((String, CallActivityStep?) -> Void)? { get set }
    #endif

    func join(callID: String, access: @MainActor () async throws -> AudioAccess) async
}

@Observable
final class CallAudio: CallAudioClient {
    private(set) var status = "Starting audio…"
    private(set) var canRetry = false
    private(set) var receivedPackets: UInt64 = 0
    private(set) var connectedCallID: String?
    private var room: Room?
    #if DEBUG
    var trace: ((String, CallActivityStep?) -> Void)?

    private func record(_ detail: String, step: CallActivityStep? = nil) {
        trace?(detail, step)
    }
    #endif

    func join(callID: String, access: @MainActor () async throws -> AudioAccess) async {
        let started = ContinuousClock.now
        let previousRoom = room
        let current = Room(roomOptions: RoomOptions(reportRemoteTrackStatistics: true))
        room = current
        canRetry = false
        receivedPackets = 0
        status = "Checking microphone permission…"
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
            status = "Connecting to audio…"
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
            try await monitor(current, callID: callID, started: started)
        } catch {
            if !Task.isCancelled && room === current {
                status = (error as? AudioFailure)?.message ?? "Audio connection failed. Try again."
                canRetry = true
                #if DEBUG
                if !(error is AudioFailure) { record("LiveKit connection failed", step: .incomingAudio) }
                #endif
            }
        }

        // SwiftUI cancels the task when the call ends. Disconnect in a fresh task
        // so LiveKit can finish cleanup even when the call task is already canceled.
        await Task { await current.disconnect() }.value
        #if DEBUG
        if connected { record("Audio disconnected") }
        #endif
        if room === current { room = nil }
    }

    private func monitor(_ current: Room, callID: String, started: ContinuousClock.Instant) async throws {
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
                let inbound = peerAudio?.track?.statistics?.inboundRtpStream ?? []
                receivedPackets = inbound.compactMap(\.packetsReceived).reduce(0, +)
                if receivedPackets > 0 && connectedCallID != callID { connectedCallID = callID }
                #if DEBUG
                if !sawPeerAudio && receivedPackets > 0 {
                    record("Received peer audio packets", step: .incomingAudio)
                    record("Audio startup to first observed peer packets · \(started.duration(to: .now).traceMilliseconds) ms")
                    sawPeerAudio = true
                }
                #endif
                status = receivedPackets > 0 ? "Live · sending and receiving"
                    : "Mic on · waiting for peer audio"
            case .reconnecting, .connecting:
                #if DEBUG
                if !reconnecting {
                    record("LiveKit reconnecting", step: .incomingAudio)
                    reconnecting = true
                }
                #endif
                status = "Reconnecting audio…"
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
