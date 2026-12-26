import CryptoKit
import Foundation

// Signed bytes come from locally selected, typed inputs. There is no profile
// negotiation on the wire. The old profile is built for regression tests only.
enum ApprovalV3 {
    #if SC_M1_FIXTURE
    static let suite: UInt16 = 1
    static let wireSuite = "0001"
    static let mediaDomain = "SecureCom media v3"
    #else
    static let suite: UInt16 = 2
    static let wireSuite = "0002"
    static let mediaDomain = "SecureCom SFrame media v3"
    #endif

    enum Rejection: Error { case encoding, identity, timing, signature, submission }

    struct Call {
        var approvalOrigin: String
        var mediaOrigin: String
        var id: String
        var initiator: UInt8
        var participants: [String]
        var devices: [Data]
        var suite: UInt16 = ApprovalV3.suite
    }

    struct Consent {
        var slot: UInt8
        var challenge: String
        var issued: UInt64
        var expiry: UInt64
        var nonce: Data
        var spki: Data
    }

    struct Record {
        var consent: Consent
        var signature: Data
        var accepted: UInt64
    }

    struct Verified {
        let callID: String
        let participants: [String]
        let mediaOrigin: String
        let transcript: Data
        let own: Data
        let peer: Data
        let slot: UInt8
        let client: Bool
        let deadline: ContinuousClock.Instant
        fileprivate init(_ t: Data, _ records: [Record], _ slot: UInt8, _ call: Call,
                         deadline: ContinuousClock.Instant) {
            self.deadline = deadline
            callID = call.id
            participants = call.participants
            mediaOrigin = call.mediaOrigin
            transcript = t
            own = records[Int(slot)-1].consent.spki
            peer = records[2-Int(slot)].consent.spki
            self.slot = slot
            client = slot == call.initiator
        }
    }

    static let prefix = Data([0x30,0x82,0x07,0xb2,0x30,0x0b,0x06,0x09,0x60,0x86,0x48,
                              0x01,0x65,0x03,0x04,0x03,0x12,0x03,0x82,0x07,0xa1,0x00])
    static let maxTime: UInt64 = 9_007_199_254_740_991

    static func hash(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    // The trusted comparison comes from local provisioning.
    // Never populate it from the directory response being validated.
    static func checkPair(_ call: Call, compared: Data, ownSlot: UInt8, ownKey: Data) throws {
        guard (1...2).contains(ownSlot), call.devices.count == 2,
              call.devices[Int(ownSlot)-1] == ownKey else { throw Rejection.identity }
        _ = try context(call)
        let domain = try field(call.approvalOrigin) + field(call.mediaOrigin)
        var bytes = try field("SecureCom pair v1") + field(domain)
        for (index, raw) in call.devices.enumerated() {
            bytes.append(UInt8(index+1))
            bytes += try field(raw)
        }
        guard hash(bytes) == compared else { throw Rejection.identity }
    }

    static func checkChallenge(_ c: Consent, now: UInt64) throws {
        guard now > 0, now <= maxTime, c.issued > 0, c.issued <= maxTime - 60_000,
              c.issued <= now + 5_000, c.expiry == c.issued + 60_000, now < c.expiry
        else { throw Rejection.timing }
    }
    static func be<T: FixedWidthInteger>(_ n: T) -> Data {
        withUnsafeBytes(of: n.bigEndian) { Data($0) }
    }
    static func field(_ d: Data) throws -> Data {
        guard let size = UInt16(exactly: d.count) else { throw Rejection.encoding }
        return be(size) + d
    }
    static func field(_ s: String) throws -> Data {
        guard !s.isEmpty, s.utf8.allSatisfy({ (33...126).contains($0) || $0 == 32 })
        else { throw Rejection.encoding }
        return try field(Data(s.utf8))
    }
    static func uuid(_ s: String) throws -> Data {
        guard let value = UUID(uuidString: s), s == value.uuidString.lowercased(),
              value.uuid.6 >> 4 == 4, value.uuid.8 >> 6 == 2 else { throw Rejection.encoding }
        return withUnsafeBytes(of: value.uuid) { Data($0) }
    }
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ text: String, count: Int, url: Bool = false) throws -> Data {
        guard count >= 0, count <= 8192, text.utf8.count <= 10924 else { throw Rejection.encoding }
        var encoded = text
        if url {
            encoded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        }
        guard let raw = Data(base64Encoded: encoded), raw.count == count,
              (url ? base64URL(raw) : raw.base64EncodedString()) == text else { throw Rejection.encoding }
        return raw
    }

    static func context(_ call: Call) throws -> Data {
        guard call.suite == suite, (1...2).contains(call.initiator),
              call.participants.count == 2, Set(call.participants + [call.id]).count == 3,
              call.devices.count == 2, call.devices[0] != call.devices[1] else { throw Rejection.identity }
        let domain = try field(call.approvalOrigin) + field(call.mediaOrigin)
        var descriptor = try field("SecureCom call v3") + be(call.suite) + field(domain)
        descriptor += try uuid(call.id)
        descriptor.append(call.initiator)
        for i in 0..<2 {
            guard call.devices[i].count == 1952 else { throw Rejection.identity }
            _ = try MLDSA65.PublicKey(rawRepresentation: call.devices[i])
            descriptor.append(UInt8(i+1))
            descriptor += hash(call.devices[i])
            descriptor += try uuid(call.participants[i])
        }
        return try hash(descriptor + field("securecom-" + call.id))
    }

    static func message(_ call: Call, _ c: Consent) throws -> Data {
        guard (1...2).contains(c.slot), c.nonce.count == 32, c.spki.count == 1974,
              c.spki.starts(with: prefix), !call.devices.contains(Data(c.spki.dropFirst(prefix.count))),
              c.challenge != call.id, !call.participants.contains(c.challenge) else { throw Rejection.encoding }
        guard c.issued > 0, c.issued <= maxTime - 60_000, c.expiry == c.issued + 60_000
        else { throw Rejection.timing }
        _ = try MLDSA65.PublicKey(rawRepresentation: Data(c.spki.dropFirst(prefix.count)))
        var payload = try field("SecureCom consent v3") + context(call)
        payload.append(c.slot)
        payload += try uuid(c.challenge)
        payload += be(c.issued) + be(c.expiry) + c.nonce + hash(c.spki)
        guard payload.count == 151 else { throw Rejection.encoding }
        return Data(("SecureCom approval v3\n" + base64URL(payload)).utf8)
    }

    static func envelope(_ call: Call, _ record: Record) throws -> Data {
        let c = record.consent
        let bytes = try message(call, c)
        let key = try MLDSA65.PublicKey(rawRepresentation: call.devices[Int(c.slot)-1])
        guard record.signature.count == 3309, key.isValidSignature(record.signature, for: bytes)
        else { throw Rejection.signature }
        return try field(bytes) + field(record.signature) + field(c.spki)
    }

    // This check runs once when both records are observed. The caller supplies remaining
    // local monotonic budgets. A previously accepted challenge may have since expired.
    static func verify(_ call: Call, _ records: [Record], ownSlot: UInt8, submitted: Data,
                       now: UInt64, waitRemaining: UInt64, leaseRemaining: UInt64,
                       observedAt: ContinuousClock.Instant = .now) throws -> Verified {
        guard (1...2).contains(ownSlot), records.map(\.consent.slot) == [1, 2],
              records[0].consent.spki != records[1].consent.spki,
              records[0].consent.challenge != records[1].consent.challenge else { throw Rejection.identity }
        guard now > 0, now <= maxTime, (1...60_000).contains(waitRemaining),
              (1...35_000).contains(leaseRemaining) else { throw Rejection.timing }
        var input = try field("SecureCom accepted v3") + context(call)
        for record in records {
            let c = record.consent
            let bytes = try envelope(call, record)
            guard c.issued <= record.accepted, record.accepted < c.expiry,
                  record.accepted <= now + 5_000, now <= c.issued + 160_000 else { throw Rejection.timing }
            if c.slot == ownSlot && submitted != bytes { throw Rejection.submission }
            input += bytes
        }
        let first = min(records[0].accepted, records[1].accepted)
        let last = max(records[0].accepted, records[1].accepted)
        guard last < first + 60_000, now < last + 35_000 else { throw Rejection.timing }
        // Future wall-clock tolerance cannot lengthen local authorization.
        let budget = min(leaseRemaining, last + 35_000 - now)
        return Verified(hash(input), records, ownSlot, call,
                        deadline: observedAt.advanced(by: .milliseconds(Int64(budget))))
    }

    static func generation(_ transcript: Data, number: UInt32, recovery: String? = nil) throws -> Data {
        guard transcript.count == 32, number != 0 else { throw Rejection.encoding }
        var input = try field(mediaDomain) + transcript + be(number)
        if let recovery { input += try Data([1]) + uuid(recovery) }
        else { input.append(0) }
        return hash(input)
    }
}
