import CryptoKit
import Foundation

nonisolated enum V3Codec {
    static func uuid(_ text: String) throws -> String {
        guard text.utf8.count == 36, let uuid = UUID(uuidString: text), uuid.uuid.6 >> 4 == 4,
              uuid.uuid.8 >> 6 == 2, text.utf8.elementsEqual(uuid.uuidString.lowercased().utf8)
        else { throw V3Error.invalid }
        return text
    }

    static func distinct(_ ids: String?...) throws {
        let present = try ids.compactMap { try $0.map(uuid) }
        guard Set(present).count == present.count else { throw V3Error.invalid }
    }

    static func bytes(_ text: String, size: ClosedRange<Int>, url: Bool = false) throws -> Data {
        let maxLength = (size.upperBound + 2) / 3 * 4
        guard text.utf8.count <= maxLength else { throw V3Error.size }
        var encoded = text
        if url {
            encoded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        }
        guard let data = Data(base64Encoded: encoded), size.contains(data.count) else { throw V3Error.encoding }
        var canonical = data.base64EncodedString()
        if url {
            canonical = canonical.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        guard canonical.utf8.elementsEqual(text.utf8) else { throw V3Error.encoding }
        return data
    }

    static func spki(_ data: Data) throws {
        // RFC 9881 ML-DSA-65 SubjectPublicKeyInfo, absent parameters, zero spare bits.
        let header: [UInt8] = [0x30,0x82,0x07,0xb2,0x30,0x0b,0x06,0x09,0x60,0x86,0x48,
                              0x01,0x65,0x03,0x04,0x03,0x12,0x03,0x82,0x07,0xa1,0x00]
        guard data.count == 1974, data.starts(with: header),
              let key = try? MLDSA65.PublicKey(rawRepresentation: Data(data.dropFirst(header.count))),
              data == Data(header) + key.rawRepresentation else { throw V3Error.encoding }
    }
}

nonisolated enum V3Request {
    enum End: String { case cancel, hangup }

    case directory, call
    case state(callID: String? = nil, session: String? = nil, renew: Bool = false, recoveryID: String? = nil)
    case challenge(callID: String, spki: Data)
    case approve(callID: String, challengeID: String, signature: Data, optional: Data?)
    case approvalRecord(callID: String, slot: UInt8)
    case relayPush(callID: String, seq: UInt32, data: Data)
    case relayPull(callID: String, after: UInt32)
    case token(callID: String, requestID: String, participant: String)
    case hangup(callID: String, action: End)

    var path: String {
        switch self {
        case .directory: "directory"
        case .call: "call"
        case .state: "state"
        case .challenge: "challenge"
        case .approve: "approve"
        case .approvalRecord: "approvalRecord"
        case .relayPush: "relayPush"
        case .relayPull: "relayPull"
        case .token: "token"
        case .hangup: "hangup"
        }
    }

    var callID: String? {
        switch self {
        case .directory, .call: nil
        case .state(let id, _, _, _): id
        case .challenge(let id, _), .approvalRecord(let id, _), .relayPull(let id, _), .hangup(let id, _),
             .approve(let id, _, _, _), .relayPush(let id, _, _), .token(let id, _, _): id
        }
    }

    func body() throws -> Data {
        var fields: [String: Any] = ["protocol": "sc3", "suite": "0002"]
        if let callID { fields["callID"] = try V3Codec.uuid(callID) }
        switch self {
        case .directory, .call: break
        case .state(let id, let session, let renew, let recoveryID):
            try V3Codec.distinct(id, session, recoveryID)
            if let session {
                guard id != nil else { throw V3Error.invalid }
                fields["audioSession"] = session
            }
            if renew {
                guard let id, session != nil else { throw V3Error.invalid }
                fields["audioCall"] = id
                if let recoveryID { fields["recoveryID"] = recoveryID }
            } else if recoveryID != nil { throw V3Error.invalid }
        case .challenge(_, let spki):
            try V3Codec.spki(spki)
            fields["spki"] = spki.base64EncodedString()
        case .approve(let id, let challenge, let signature, let optional):
            try V3Codec.distinct(id, challenge)
            guard signature.count == 3309 else { throw V3Error.invalid }
            fields["challengeID"] = challenge
            fields["mlDsaSignature"] = signature.base64EncodedString()
            fields["audioLease"] = "v2"
            if let optional {
                guard (8...72).contains(optional.count),
                      let signature = try? P256.Signing.ECDSASignature(derRepresentation: optional),
                      signature.derRepresentation == optional else { throw V3Error.invalid }
                fields["ecdsaSignature"] = optional.base64EncodedString()
            }
        case .approvalRecord(_, let slot):
            guard (1...2).contains(slot) else { throw V3Error.invalid }
            fields["slot"] = slot
        case .relayPush(_, let seq, let data):
            guard seq > 0, (1...8192).contains(data.count) else { throw V3Error.invalid }
            fields["seq"] = seq
            fields["data"] = data.base64EncodedString()
        case .relayPull(_, let after):
            fields["after"] = after
        case .token(let id, let request, let participant):
            try V3Codec.distinct(id, request, participant)
            fields["requestID"] = request
            fields["presence"] = "v1"
            fields["recovery"] = "v1"
            fields["audioLease"] = "v2"
        case .hangup(_, let action): fields["action"] = action.rawValue
        }
        let body = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes, .sortedKeys])
        guard body.count <= WireJSON.limit else { throw V3Error.size }
        return body
    }

    /// This conflict permits only a retry of the same unconsumed cursor.
    /// It is never a successful read, an acknowledgement or a lease grant.
    func checkPendingPull(_ data: Data) throws {
        guard case .relayPull(let id, let after) = self else { throw V3Error.invalid }
        var fields = try WireFields(WireJSON.parse(data))
        guard try fields.take("protocol").text() == "sc3",
              try fields.take("suite").text() == "0002",
              try fields.take("code").text() == "RELAY_PULL_PENDING",
              try fields.take("callID").text() == id,
              try fields.take("after").uint(0...UInt64(UInt32.max)) == UInt64(after)
        else { throw V3Error.invalid }
        try fields.finish()
    }

    func decode(_ data: Data, profile: CallDeployment) throws -> V3Reply {
        var fields = try WireFields(WireJSON.parse(data))
        guard try fields.optional("protocol")?.text() == "sc3", try fields.optional("suite")?.text() == "0002"
        else { throw V3Error.incompatible }
        let id = try fields.optional("callID").map { try V3Codec.uuid($0.text()) }
        guard callID == nil || callID == id else { throw V3Error.invalid }
        let result: V3Reply
        switch self {
        case .directory:
            guard id == nil else { throw V3Error.invalid }
            result = .directory(try PeerDirectory(fields: &fields, profile: profile))
        case .state, .call, .approve, .hangup:
            result = .view(try V3View(fields: &fields, callID: id, request: self))
        case .challenge(let id, _):
            result = .challenge(try V3Challenge(fields: &fields, callID: id))
        case .approvalRecord(let id, let expected):
            result = .record(try V3Record(fields: &fields, callID: id, expected: expected, wire: data))
        case .relayPush(_, let seq, _):
            guard try fields.take("acceptedThrough").uint() == UInt64(seq) else { throw V3Error.invalid }
            result = .acceptedThrough(seq)
        case .relayPull(_, let after):
            if let idle = fields.optional("idle") {
                guard try idle.flag() else { throw V3Error.invalid }
                result = .idle
            } else {
                let seq = try fields.take("seq").uint(1...UInt64(UInt32.max))
                guard seq == UInt64(after) + 1 else { throw V3Error.invalid }
                result = .chunk(UInt32(seq), try V3Codec.bytes(fields.take("data").text(), size: 1...8192))
            }
        case .token(let id, let request, let participant):
            result = .credentials(try V3Credentials(fields: &fields, callID: id, requestID: request,
                                                     participant: participant, profile: profile))
        }
        try fields.finish()
        return result
    }
}

nonisolated enum V3Reply {
    case directory(PeerDirectory), view(V3View), challenge(V3Challenge), record(V3Record)
    case acceptedThrough(UInt32), idle, chunk(UInt32, Data), credentials(V3Credentials)
}
