import CryptoKit
import Foundation

extension PeerDirectory {
    nonisolated init(fields: inout WireFields, profile: CallDeployment) throws {
        let approval = try fields.take("approvalOrigin").text()
        let media = try fields.take("mediaOrigin").text()
        guard profile.matches(approval: approval, media: media) else { throw V3Error.destination }
        let entries = try fields.take("entries").list().map { value in
            var item = try WireFields(value)
            let slot = try item.take("slot").uint(1...2)
            let raw = try V3Codec.bytes(item.take("mlDsaPublicKey").text(), size: 1952...1952)
            try item.finish()
            guard (try? MLDSA65.PublicKey(rawRepresentation: raw)) != nil else { throw V3Error.invalid }
            return Entry(slot: UInt8(slot), mlDsaPublicKey: raw)
        }
        guard !entries.isEmpty, entries.count == 1 || (entries.map(\.slot) == [1, 2] &&
              entries[0].mlDsaPublicKey != entries[1].mlDsaPublicKey) else { throw V3Error.invalid }
        self.init(approvalOrigin: approval, mediaOrigin: media, entries: entries)
    }
}

nonisolated struct V3Descriptor: Equatable {
    let callID: String
    let initiatorSlot: UInt8
    let participants: [String]

    init(_ value: WireJSON) throws {
        var fields = try WireFields(value)
        callID = try fields.take("callID").text()
        initiatorSlot = try UInt8(fields.take("initiatorSlot").uint(1...2))
        participants = try [fields.take("participant1").text(), fields.take("participant2").text()]
        try V3Codec.distinct(callID, participants[0], participants[1])
        try fields.finish()
    }
}

extension V3Challenge {
    nonisolated init(fields: inout WireFields, callID: String) throws {
        self.callID = callID
        challengeID = try fields.take("challengeID").text()
        try V3Codec.distinct(callID, challengeID)
        issuedAt = try fields.take("issuedAt").uint()
        expires = try fields.take("expires").uint()
        guard expires == issuedAt + 60_000 else { throw V3Error.invalid }
        nonce = try V3Codec.bytes(fields.take("nonce").text(), size: 32...32, url: true)
        payload = try fields.take("payload").text()
        let prefix = "SecureCom approval v3\n"
        guard payload.utf8.count == 224, payload.hasPrefix(prefix) else { throw V3Error.invalid }
        _ = try V3Codec.bytes(String(payload.dropFirst(prefix.count)), size: 151...151, url: true)
        // The caller must still compare all bytes to SecureMedia's local encoding.
    }
}

/// A receipt is evidence for one slot. Keep the original wire bytes for the
/// package verifier and never interpret this object as an authorization.
nonisolated struct V3Record {
    let wire: Data
    let callID, challengeID: String
    let slot: UInt8
    let issuedAt, expires, acceptedAt: UInt64
    let nonce, spki, signature: Data

    init(fields: inout WireFields, callID: String, expected: UInt8, wire: Data) throws {
        self.wire = wire
        self.callID = callID
        slot = try UInt8(fields.take("slot").uint(1...2))
        challengeID = try fields.take("challengeID").text()
        try V3Codec.distinct(callID, challengeID)
        issuedAt = try fields.take("issuedAt").uint()
        expires = try fields.take("expires").uint()
        acceptedAt = try fields.take("acceptedAt").uint()
        guard slot == expected, expires == issuedAt + 60_000,
              issuedAt <= acceptedAt, acceptedAt < expires else { throw V3Error.invalid }
        nonce = try V3Codec.bytes(fields.take("nonce").text(), size: 32...32, url: true)
        spki = try V3Codec.bytes(fields.take("spki").text(), size: 1974...1974)
        try V3Codec.spki(spki)
        signature = try V3Codec.bytes(fields.take("mlDsaSignature").text(), size: 3309...3309)
    }
}

nonisolated struct V3Credentials {
    let url, token, presenceID, room, participant, requestID: String
    let recoveryID: String?

    init(fields: inout WireFields, callID: String, requestID: String, participant: String,
         profile: CallDeployment) throws {
        let origin = try fields.take("url").text()
        guard profile.matches(approval: profile.approval, media: origin) else { throw V3Error.destination }
        url = profile.media
        token = try fields.take("token").text()
        presenceID = try fields.take("presenceID").text()
        recoveryID = try fields.optional("recoveryID")?.text()
        self.requestID = try fields.take("requestID").text()
        self.participant = try fields.take("participant").text()
        room = try fields.take("room").text()
        try V3Codec.distinct(callID, participant, requestID, presenceID, recoveryID)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }),
              self.requestID == requestID, self.participant == participant, room == "securecom-" + callID
        else { throw V3Error.invalid }
    }
}
