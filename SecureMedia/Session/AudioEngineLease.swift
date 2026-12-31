import AVFoundation
import Foundation
import Synchronization
internal import LiveKit
internal import CProtectedMedia

// AudioManager is process-wide. One serial queue owns changes to the engine,
// including emergency shutdown. Do not call the engine from a WebRTC callback
// or hold a lock while it is starting or stopping.
final class AudioEngineLease: Sendable {
    private static let queue = DispatchQueue(label: "SecureMedia.audio", qos: .userInitiated)
    private static let owner = Mutex<UUID?>(nil)
    private let id = UUID()
    private let gate: SCProtectedGate
    private let systemInput: Bool
    private var authorized: Bool {
        !systemInput || AVAudioApplication.shared.recordPermission == .granted
    }
    private var current: Bool { Self.owner.withLock { $0 == id } }
    private var quiet: Bool {
        let audio = AudioManager.shared
        return !audio.isEngineRunning && !audio.engineAvailability.isInputAvailable
            && !audio.engineAvailability.isOutputAvailable
    }

    init(_ gate: SCProtectedGate, systemInput: Bool) throws {
        self.gate = gate
        self.systemInput = systemInput
        guard Self.owner.withLock({ value in
            guard value == nil else { return false }
            value = id
            return true
        }) else { throw ProtectedAudioCall.Refusal.busy }
        Self.queue.async { self.observe() }
    }

    private func observe() {
        guard current else { return }
        if !authorized { gate.invalidate() }
        if gate.failure != 0 {
            if !quiet { try? AudioManager.shared.setEngineAvailability(.none) }
            if quiet { return }
        }
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(10)) { self.observe() }
    }

    func interrupt() {
        gate.stop()
        Self.queue.async {
            guard self.current, !self.quiet else { return }
            try? AudioManager.shared.setEngineAvailability(.none)
        }
    }

    private func perform(_ body: @escaping @Sendable (AudioManager) throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
            Self.queue.async {
                do {
                    guard self.current else { throw ProtectedAudioCall.Refusal.engine }
                    try body(AudioManager.shared)
                    completion.resume()
                } catch {
                    self.gate.invalidate()
                    completion.resume(throwing: ProtectedAudioCall.Refusal.engine)
                }
            }
        }
    }

    func park() async throws {
        try await perform { [self] audio in
            try audio.setEngineAvailability(.none)
            guard quiet else { throw ProtectedAudioCall.Refusal.engine }
        }
    }

    func configure(manual: Bool) async throws {
        try await perform { [self] audio in
            guard authorized, manual || systemInput, gate.failure == 0 else {
                throw ProtectedAudioCall.Refusal.engine
            }
            try audio.setEngineAvailability(.none)
            guard quiet else { throw ProtectedAudioCall.Refusal.engine }
            try audio.setManualRenderingMode(manual)
            guard quiet, audio.isManualRenderingMode == manual, gate.failure == 0
            else { throw ProtectedAudioCall.Refusal.engine }
        }
    }

    func start(probes: Bool) async throws {
        try await perform { [self] audio in
            guard quiet, authorized, probes || systemInput, gate.failure == 0,
                  audio.isManualRenderingMode == probes,
                  gate.permitsCapture() != probes else { throw ProtectedAudioCall.Refusal.engine }
            try audio.setEngineAvailability(.default)
            guard authorized, gate.failure == 0, audio.isManualRenderingMode == probes,
                  probes || systemInputRunning,
                  gate.permitsCapture() != probes else {
                try audio.setEngineAvailability(.none)
                throw ProtectedAudioCall.Refusal.engine
            }
        }
    }

    // Admission alone is also true in a released manual-rendering call.
    // Confirm the OS path independently of the gate and packet counters.
    var systemInputRunning: Bool {
        guard systemInput, current, authorized else { return false }
        let audio = AudioManager.shared
        return !audio.isManualRenderingMode && audio.isEngineRunning
            && audio.engineAvailability.isInputAvailable && audio.engineAvailability.isOutputAvailable
    }

    // A failed stop retains ownership. No replacement may reuse that engine.
    func disconnect(_ room: Room?) async throws {
        interrupt()
        room?.protectedFinish()
        // Do not skip disconnect if the first stop attempt failed.
        try? await park()
        await room?.disconnect()
        try await park()
        let until = ContinuousClock.now.advanced(by:.seconds(2))
        while !gate.drained() && ContinuousClock.now < until {
            await withCheckedContinuation { completion in
                Self.queue.asyncAfter(deadline:.now() + .milliseconds(2)) { completion.resume() }
            }
        }
        guard room == nil || (room?.connectionState == .disconnected &&
              room?.localParticipant.trackPublications.isEmpty == true) else { throw ProtectedAudioCall.Refusal.engine }

        try await perform { [self] _ in
            guard quiet, gate.drained() else { throw ProtectedAudioCall.Refusal.engine }
            Self.owner.withLock { if $0 == id { $0 = nil } }
        }
    }
}
