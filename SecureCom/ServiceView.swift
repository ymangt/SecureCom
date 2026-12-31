import Foundation

/// Only call views carry the two service verdicts. They remain display state
/// until the independent consent verifier accepts the records.
nonisolated struct V3View {
    let state: CallState
    let descriptor: V3Descriptor?
    let acceptedSlots: [UInt8]
    // Only a session-scoped reply can establish this. Never cache it in
    // the observable UI state or infer it from an empty missingAudio list.
    private(set) var audioPresenceReady: Bool?

    init(fields: inout WireFields, callID: String?, request: V3Request) throws {
        var state = CallState()
        state.callID = callID
        state.ended = try fields.take("ended").flag()
        state.roomAccess = try fields.take("roomAccess").flag()
        var results = try WireFields(fields.take("results"))
        guard let callID else {
            guard case .state = request, !state.ended, !state.roomAccess else { throw V3Error.invalid }
            try results.finish()
            self.state = state
            descriptor = nil
            acceptedSlots = []
            return
        }

        guard let initiator = try Person(rawValue: fields.take("initiator").text()) else { throw V3Error.invalid }
        state.initiator = initiator
        var verified = [UInt8]()
        for person in [Person.john, .mark] {
            var entry = try WireFields(results.take(person.rawValue))
            guard let required = try SignatureResult(rawValue: entry.take("mlDsa").text()),
                  let optional = try SignatureResult(rawValue: entry.take("ecdsa").text()),
                  [.pending, .verified, .invalid, .expired, .missing].contains(required)
            else { throw V3Error.invalid }
            try entry.finish()
            state.results[person.rawValue] = ApprovalResult(mlDsa: required, ecdsa: optional)
            if required == .verified { verified.append(person == .john ? 1 : 2) }
        }
        try results.finish()
        state.participantRemovalPending = try fields.optional("participantRemovalPending")?.flag()
        if state.ended {
            guard !state.roomAccess else { throw V3Error.invalid }
            var terminal = try WireFields(fields.take("termination"))
            guard let reason = try CallEndReason(rawValue: terminal.take("reason").text()) else { throw V3Error.invalid }
            let by = try terminal.optional("by").map(Self.person)
            try terminal.finish()
            guard reason.isExpiry == (by == nil) else { throw V3Error.invalid }
            state.termination = CallTermination(by: by, reason: reason)
            state.roomClosurePending = try fields.optional("roomClosurePending")?.flag()
            if reason == .invitationExpired {
                guard verified.isEmpty, state.roomClosurePending == nil, state.participantRemovalPending == nil
                else { throw V3Error.invalid }
            }
            descriptor = nil
            acceptedSlots = []
        } else {
            if case .hangup = request { throw V3Error.invalid }
            let frozen = try V3Descriptor(fields.take("descriptor"))
            let slots = try fields.take("acceptedSlots").list().map { try UInt8($0.uint(1...2)) }
            guard frozen.callID == callID, frozen.initiatorSlot == (initiator == .john ? 1 : 2),
                  slots == verified, state.roomAccess == (slots == [1, 2]) else { throw V3Error.invalid }
            descriptor = frozen
            acceptedSlots = slots
            if slots.count == 1 {
                state.approvalRemainingMs = try Int64(fields.take("approvalRemainingMs").uint(1...60_000))
            }
            if state.roomAccess {
                state.audioLeaseRemainingMs = try Int64(fields.take("audioLeaseRemainingMs").uint(1...35_000))
                if let missing = fields.optional("missingAudio") {
                    state.missingAudio = try Self.people(missing)
                }
                if let recovery = fields.optional("recoveryID") {
                    let id = try recovery.text()
                    try V3Codec.distinct(callID, frozen.participants[0], frozen.participants[1], id)
                    state.recoveryID = id
                    state.awaitingAudio = try Self.people(fields.take("awaitingAudio"))
                }
                if case .state(_, let session?, let renew, let expected) = request {
                    let current = try fields.take("audioSessionCurrent").flag()
                    let renewed = try fields.take("audioLeaseRenewed").flag()
                    let listening = try fields.take("audioPresenceReady").flag()
                    guard !listening || (current && state.missingAudio?.isEmpty != false)
                    else { throw V3Error.invalid }
                    audioPresenceReady = listening
                    try V3Codec.distinct(callID, frozen.participants[0], frozen.participants[1], session, state.recoveryID)
                    guard !renewed || (current && listening && renew && state.recoveryID == expected)
                    else { throw V3Error.invalid }
                    state.audioSessionCurrent = current
                    state.audioLeaseRenewed = renewed
                }
            }
        }
        self.state = state
    }

    private static func person(_ value: WireJSON) throws -> Person {
        guard let person = try Person(rawValue: value.text()) else { throw V3Error.invalid }
        return person
    }

    private static func people(_ value: WireJSON) throws -> [String] {
        let names = try value.list().map { try person($0).rawValue }
        guard Set(names).count == names.count else { throw V3Error.invalid }
        return names
    }
}
