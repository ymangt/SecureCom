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

/// Three setup decisions, followed by individually numbered renewals.
/// The session and generation cannot change during this attempt.
nonisolated enum AudioDecision: UInt64, Sendable {
    case begin = 1, activate, release, renew
}

nonisolated struct InitialAudioGrant: Sendable {
    let decision: AudioDecision
    let callID: String
    let slot: UInt8
    let session: String
    let deadline: ContinuousClock.Instant
    let foreground, intent, permission, presence: Bool
    let requestedAt: ContinuousClock.Instant
    let revision: UInt64

    var grant: MediaGrant {
        MediaGrant(callID: callID, slot: slot, sessionID: session, recoveryID: nil,
                   generation: 1, revision: revision, deadline: deadline, requestedAt: requestedAt,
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
    struct Proof: Sendable, Equatable {
        let at: ContinuousClock.Instant
        let sent, inserted: UInt64
    }
    var duplexProgress: Proof?

    // A buffered peer TRACK can become consumable inside publish(). In
    // that case the other phone may already be waiting for our ARMED.
    var needsPoll: Bool { [.binding, .probes, .ready, .released].contains(stage) }

    func validate(after previous: Self?, decision: AudioDecision) throws {
        let released = stage == .released
        guard generation == 1, capture == released, systemInput == released,
              released || (!playout && inserted == 0 && duplexProgress == nil) else { throw V3Error.invalid }
        switch decision {
        case .begin: guard stage.rawValue <= Stage.refreshing.rawValue else { throw V3Error.invalid }
        case .activate:
            guard [.activating, .receipt, .confirmed].contains(stage) else { throw V3Error.invalid }
        case .release, .renew: guard released else { throw V3Error.invalid }
        }
        if let previous {
            guard previous.stage.rawValue <= stage.rawValue,
                  previous.sent <= sent, previous.sealed <= sealed, previous.probes <= probes,
                  previous.received <= received, previous.inserted <= inserted else { throw V3Error.invalid }
            if let prior = previous.duplexProgress {
                guard let duplexProgress, duplexProgress.at >= prior.at, playout else { throw V3Error.invalid }
            }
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
        guard let matched = latest.duplexProgress else { return false }
        return latest.systemInput && latest.capture && latest.playout && latest.received > confirmed.received
            && matched.sent > confirmed.sent && matched.inserted > confirmed.inserted
            && matched.sent <= latest.sent && matched.inserted <= latest.inserted
    }
}

typealias AudioRetirement = ProtectedAudioCall.Retirement
