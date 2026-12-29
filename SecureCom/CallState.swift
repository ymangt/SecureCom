import Foundation

nonisolated enum Person: String, Codable, CaseIterable, Identifiable {
    case john = "John"
    case mark = "Mark"

    var id: Self { self }
    var peer: Person { self == .john ? .mark : .john }
}

nonisolated enum CallEndReason: String, Codable {
    case canceled, declined, withdrew, hungUp, invitationExpired, approvalExpired, reconnectExpired

    var isExpiry: Bool {
        switch self {
        case .invitationExpired, .approvalExpired, .reconnectExpired: true
        case .canceled, .declined, .withdrew, .hungUp: false
        }
    }

    var actionTitle: String {
        switch self {
        case .canceled: "Cancel"
        case .declined: "Decline"
        case .withdrew: "Withdraw"
        case .hungUp: "Hang Up"
        case .invitationExpired, .approvalExpired, .reconnectExpired: "End Call"
        }
    }

    var outcome: String {
        switch self {
        case .canceled: "canceled the call"
        case .declined: "declined the call"
        case .withdrew: "withdrew approval"
        case .hungUp: "hung up"
        case .invitationExpired: "unanswered invitation expired"
        case .approvalExpired: "approval window expired"
        case .reconnectExpired: "reconnection timed out"
        }
    }
}

nonisolated struct CallTermination: Decodable {
    let by: Person?
    let reason: CallEndReason
}

struct Enrollment: Codable {
    let person: Person
    let server: URL
    let session: String
    let ecdsaEnrolled: Bool
}

nonisolated enum SignatureResult: String, Codable {
    case pending, verified, invalid, missing, expired, unavailable, notChecked

    var title: String {
        switch self {
        case .pending: "Pending"
        case .verified: "Verified"
        case .invalid: "Invalid signature"
        case .missing: "Signature missing"
        case .expired: "Expired"
        case .unavailable: "Unavailable"
        case .notChecked: "Not checked"
        }
    }
}

nonisolated struct ApprovalResult: Decodable, Equatable {
    let mlDsa: SignatureResult
    let ecdsa: SignatureResult
}

nonisolated struct CallState: Decodable {
    var callID: String?
    var initiator: Person?
    var ended = false
    var termination: CallTermination?
    var results: [String: ApprovalResult] = [:]
    var roomAccess = false
    var roomClosurePending: Bool?
    var participantRemovalPending: Bool?
    var changeVersion: String?
    var missingAudio: [String]?
    var recoveryID: String?
    var awaitingAudio: [String]?
    var approvalRemainingMs: Int64?
    var audioLeaseRemainingMs: Int64?
    var audioSessionCurrent: Bool?
    var audioLeaseRenewed: Bool?
    var audioDeadline: ContinuousClock.Instant?

    var bothApproved: Bool {
        Person.allCases.allSatisfy { results[$0.rawValue]?.mlDsa == .verified }
    }

    // Local display estimate only. A clock tick never changes call state.
    var estimatedApprovalExpiry: ContinuousClock.Instant?
    #if DEBUG || SC_CAPTURE
    // Local correlation is never decoded from the server.
    var observationID: String?
    var observationEpoch: String?
    #endif
    private enum CodingKeys: String, CodingKey {
        case callID, initiator, ended, termination, results, roomAccess, roomClosurePending, participantRemovalPending, missingAudio, recoveryID, awaitingAudio
        case approvalRemainingMs, audioLeaseRemainingMs, audioSessionCurrent, audioLeaseRenewed
    }
}
