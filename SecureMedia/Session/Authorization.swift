import Foundation

public enum ProtectedStage: String, Sendable {
    case fresh, handshake, confirming, accepting, accepted, matching, matched
    case tracking, binding, arming, probes, ready, refreshing, activating, receipt, confirmed, released
    case pausing, paused, parking, parked, replacing, replaced, available, resuming, closed
}

// Supplied by the authorized local call owner. The service never chooses
// these flags, the admission revision, or the monotonic deadline.
public struct MediaGrant: Sendable {
    let callID: String
    let slot: UInt8
    let sessionID: String
    let recoveryID: String?
    let generation: UInt32
    let revision: UInt64
    let deadline: ContinuousClock.Instant
    let requestedAt: ContinuousClock.Instant
    let foreground, intent, permission, presence: Bool

    public init(callID: String, slot: UInt8, sessionID: String, recoveryID: String?,
                generation: UInt32, revision: UInt64, deadline: ContinuousClock.Instant,
                foreground: Bool, intent: Bool, permission: Bool, presence: Bool) {
        self.init(callID:callID, slot:slot, sessionID:sessionID, recoveryID:recoveryID,
                  generation:generation, revision:revision, deadline:deadline, requestedAt:.now,
                  foreground:foreground, intent:intent, permission:permission, presence:presence)
    }

    /// For network decisions use the monotonic request start, including
    /// response and queue time in the budget for applying a renewal.
    public init(callID: String, slot: UInt8, sessionID: String, recoveryID: String?,
                generation: UInt32, revision: UInt64, deadline: ContinuousClock.Instant,
                requestedAt: ContinuousClock.Instant,
                foreground: Bool, intent: Bool, permission: Bool, presence: Bool) {
        self.callID = callID
        self.slot = slot
        self.sessionID = sessionID
        self.recoveryID = recoveryID
        self.generation = generation
        self.revision = revision
        self.deadline = deadline
        self.requestedAt = requestedAt
        self.foreground = foreground
        self.intent = intent
        self.permission = permission
        self.presence = presence
    }
}
