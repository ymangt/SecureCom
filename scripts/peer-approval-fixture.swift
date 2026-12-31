import CryptoKit
import Foundation

// Synthetic signing and approval exchange shared by the peer-only and room tests.
// No private credential or derived media material leaves the child process.
enum ApprovalFixture {
    typealias V = ApprovalV3
    enum Stop: Error { case invalid }

    static func send(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func input() throws -> String {
        guard let s = readLine(), s.utf8.count <= 16_384 else { throw Stop.invalid }
        return s
    }

    struct Result {
        let binding: ApprovalV3.Verified
        let call: ApprovalV3.Call
        let ownKey, compared: Data
        let records: [Data]
        let submitted: Data
        let observedAt: ContinuousClock.Instant
    }

    typealias Prepare = (V.Call, Data, V.Consent, String, UInt64) async throws -> String

    static func exchange(slot: UInt8, initiator: UInt8, spki: Data, approval: String, origin: String,
                         prepare: Prepare? = nil) async throws -> Result {
        guard (1...2).contains(slot), (1...2).contains(initiator) else { throw Stop.invalid }
        let own = Int(slot) - 1
        let key = try MLDSA65.PrivateKey()
        send(key.publicKey.rawRepresentation.base64EncodedString())
        send(spki.base64EncodedString())
        // Published negative and positive ML-DSA-65 signature checks from the
        // pinned OpenSSL distribution. These vectors have a nonempty context.
        for expected in [false, true] {
            let publicKey = try MLDSA65.PublicKey(rawRepresentation: V.decode(input(), count: 1952))
            let signature = try V.decode(input(), count: 3309)
            guard let message = try Data(base64Encoded: input()),
                  let context = try Data(base64Encoded: input()), !context.isEmpty,
                  publicKey.isValidSignature(signature, for: message, context: context) == expected
            else { throw Stop.invalid }
        }
        let id = try input()
        let compared = try V.decode(input(), count: 32)
        let devices = try (0...1).map { _ in try V.decode(input(), count: 1952) }
        let spkis = try (0...1).map { _ in try V.decode(input(), count: 1974) }
        guard devices[own] == key.publicKey.rawRepresentation, spkis[own] == spki else { throw Stop.invalid }
        let call = V.Call(approvalOrigin: approval, mediaOrigin: origin,
                          id: id, initiator: initiator,
                          participants: ["00000000-0000-4000-8000-000000000001","00000000-0000-4000-8000-000000000002"],
                          devices: devices)
        try V.checkPair(call, compared: compared, ownSlot: slot, ownKey: key.publicKey.rawRepresentation)
        let now: UInt64 = 1_800_000_000_000
        let consents = (0...1).map { i in
            V.Consent(slot: UInt8(i+1), challenge: "00000000-0000-4000-9000-00000000000\(i+1)",
                      issued: now - 5000, expiry: now + 55_000,
                      nonce: Data(repeating: UInt8(i+1), count: 32), spki: spkis[i])
        }
        try V.checkChallenge(consents[own], now: now)
        let expected = try V.message(call, consents[own])
        let challenge = try V.decode(input(), count: 224)
        let message: Data
        if let prepare {
            let canonical = try await prepare(call, compared, consents[own], String(decoding:challenge,as:UTF8.self), now)
            message = Data(canonical.utf8)
        } else {
            message = expected
        }
        guard message == challenge, message == expected else { throw Stop.invalid }
        send(try V.context(call).base64EncodedString())
        send(message.base64EncodedString())
        let signature = try key.signature(for: message)
        send(signature.base64EncodedString())
        // Check an independently generated Node signature on the same fixture bytes.
        let nodeKey = try MLDSA65.PublicKey(rawRepresentation: V.decode(input(), count: 1952))
        let nodeSig = try V.decode(input(), count: 3309)
        guard nodeKey.isValidSignature(nodeSig, for: message),
              !nodeKey.isValidSignature(nodeSig, for: message + Data([10])) else { throw Stop.invalid }
        guard try input() == "accepted:1,2" else { throw Stop.invalid }
        let observed = ContinuousClock.now
        let raw = try consents.map { _ in try Data(input().utf8) }
        let records = try consents.enumerated().map { i,c in
            try V.record(raw[i], for: call, expectedSlot: c.slot)
        }
        let submitted = V.Record(consent: consents[own], signature: signature, accepted: now-100)
        let binding = try V.verify(call, records, ownSlot: slot, submitted: V.envelope(call, submitted),
                                   now: now, waitRemaining: 50_000, leaseRemaining: 34_900, observedAt: observed)
        send(binding.transcript.base64EncodedString())
        send(try V.generation(binding.transcript, number: 1).base64EncodedString())
        return Result(binding:binding, call:call, ownKey:devices[own], compared:compared, records:raw,
                      submitted:try V.envelope(call,submitted), observedAt:observed)
    }
}
