import Foundation

// Test-only decoder for the flat /approvalRecord response. Count keys before
// decoding because keyed JSON decoders can silently merge duplicate names.
extension ApprovalV3 {
    private struct WireRecord: Decodable {
        let `protocol`, suite, callID, challengeID, nonce, spki, mlDsaSignature: String
        let issuedAt, expires, acceptedAt: UInt64
        let slot: UInt8
    }

    static func record(_ body: Data, for call: Call, expectedSlot: UInt8) throws -> Record {
        guard (1...16_384).contains(body.count), String(data: body, encoding: .utf8) != nil
        else { throw Rejection.encoding }
        var quoted = false, escaped = false, count = 0, afterComma = false
        for byte in body {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else {
                switch byte {
                case 34: quoted = true; afterComma = false
                case 58: count += 1
                case 44: afterComma = true
                case 125 where afterComma: throw Rejection.encoding
                case 9, 10, 13, 32, 48...57, 123, 125: break
                default: throw Rejection.encoding // no negative, fractional, exponent, null or array values
                }
            }
        }
        // All eleven fields are mandatory. An unknown or duplicate name would
        // either displace a mandatory name or raise the pre-decode count.
        guard count == 11, !quoted else { throw Rejection.encoding }
        let r: WireRecord
        do { r = try JSONDecoder().decode(WireRecord.self, from: body) }
        catch { throw Rejection.encoding }
        guard r.protocol == "sc3", r.suite == "0001", r.callID == call.id, r.slot == expectedSlot,
              r.acceptedAt <= maxTime else { throw Rejection.identity }
        let consent = Consent(slot: r.slot, challenge: r.challengeID, issued: r.issuedAt, expiry: r.expires,
                              nonce: try decode(r.nonce, count: 32, url: true), spki: try decode(r.spki, count: 1974))
        let record = Record(consent: consent, signature: try decode(r.mlDsaSignature, count: 3309), accepted: r.acceptedAt)
        _ = try message(call, consent)
        return record
    }
}
