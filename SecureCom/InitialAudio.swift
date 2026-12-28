import AVFAudio
import Foundation
import SecureMedia

/// Permission is a preflight only. The user must still join this exact attempt.
@MainActor
protocol MicrophoneAccess {
    var granted: Bool { get }
    func request() async -> Bool
}

struct SystemMicrophoneAccess: MicrophoneAccess {
    var granted: Bool { AVAudioApplication.shared.recordPermission == .granted }
    func request() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

/// Three distinct decisions on generation one. There is no recovery, renewal
/// or replay of the token on this path.
nonisolated enum AudioDecision: UInt64, Sendable {
    case begin = 1, activate, release
}

nonisolated struct InitialAudioGrant: Sendable {
    let decision: AudioDecision
    let callID: String
    let slot: UInt8
    let session: String
    let deadline: ContinuousClock.Instant
    let foreground, intent, permission, presence: Bool

    var grant: MediaGrant {
        MediaGrant(callID: callID, slot: slot, sessionID: session, recoveryID: nil,
                   generation: 1, revision: decision.rawValue, deadline: deadline,
                   foreground: foreground, intent: intent, permission: permission, presence: presence)
    }
}

/// A keyless observation from the same protected actor. No room, participant,
/// track identifier, token, network bytes or audio samples cross this boundary.
nonisolated struct InitialAudioSample: Sendable, Equatable {
    enum Stage: Int, Sendable {
        case matching, tracking, binding, arming, probes, ready, refreshing
        case activating, receipt, confirmed, released
    }
    let stage: Stage
    let generation: UInt32
    let sealed, sent, probes, received, inserted: UInt64
    let capture, systemInput, playout: Bool

    // A buffered peer TRACK can become consumable inside publish(). In
    // that case the other phone may already be waiting for our ARMED.
    var needsPoll: Bool { [.binding, .probes, .ready, .released].contains(stage) }

    func validate(after previous: Self?, decision: AudioDecision) throws {
        let released = stage == .released
        guard generation == 1, capture == released, systemInput == released,
              released || (!playout && inserted == 0) else { throw V3Error.invalid }
        switch decision {
        case .begin: guard stage.rawValue <= Stage.refreshing.rawValue else { throw V3Error.invalid }
        case .activate:
            guard [.activating, .receipt, .confirmed].contains(stage) else { throw V3Error.invalid }
        case .release: guard released else { throw V3Error.invalid }
        }
        if let previous {
            guard previous.stage.rawValue <= stage.rawValue,
                  previous.sent <= sent, previous.sealed <= sealed, previous.probes <= probes,
                  previous.received <= received, previous.inserted <= inserted else { throw V3Error.invalid }
        }
        if stage.rawValue >= Stage.ready.rawValue {
            guard sent >= 2, probes >= 2 else { throw V3Error.invalid }
        }
        if [.activating, .receipt, .confirmed].contains(stage) {
            guard sealed == sent else { throw V3Error.invalid }
        }
    }
}

/// Progress is measured relative to the frozen probe boundary. Never infer
/// post-activation delivery from the count of authenticated setup frames.
nonisolated struct InitialAudioProgress: Sendable, Equatable {
    private(set) var latest: InitialAudioSample?
    private(set) var confirmed: InitialAudioSample?

    mutating func record(_ sample: InitialAudioSample, decision: AudioDecision) throws {
        try sample.validate(after: latest, decision: decision)
        if sample.stage == .confirmed { confirmed = sample }
        if sample.stage == .released, confirmed == nil { throw V3Error.invalid }
        latest = sample
    }

    var hasDuplexProgress: Bool {
        guard let latest, let confirmed, latest.stage == .released else { return false }
        return latest.systemInput && latest.capture && latest.playout
            && latest.sent > confirmed.sent && latest.received > confirmed.received
            && latest.inserted > confirmed.inserted
    }
}
