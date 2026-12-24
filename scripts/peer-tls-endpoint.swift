import CryptoKit
import Foundation

// A single disposable endpoint driven by the local Node fixture over pipes.
// Only synthetic public records and TLS wire bytes are exchanged. No app imports.
@main
struct Endpoint {
    typealias V = ApprovalV3
    enum Stop: Error { case invalid }

    static func send(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func input() throws -> String {
        guard let s = readLine(), s.utf8.count <= 16_384 else { throw Stop.invalid }
        return s
    }

    static func main() {
        do { try run() }
        catch { FileHandle.standardError.write(Data("Fixture endpoint stopped\n".utf8)); exit(1) }
    }

    static func run() throws {
        guard CommandLine.arguments.count == 3, let slot = UInt8(CommandLine.arguments[1]),
              let initiator = UInt8(CommandLine.arguments[2]), (1...2).contains(slot),
              (1...2).contains(initiator) else { throw Stop.invalid }
        let own = Int(slot) - 1
        let key = try MLDSA65.PrivateKey()
        let owner = try PeerHarness()
        defer { owner.close() }
        send(key.publicKey.rawRepresentation.base64EncodedString())
        send(owner.spki.base64EncodedString())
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
        guard devices[own] == key.publicKey.rawRepresentation, spkis[own] == owner.spki else { throw Stop.invalid }
        let call = V.Call(approvalOrigin: "https://approval.invalid", mediaOrigin: "wss://media.invalid",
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
        let message = try V.message(call, consents[own])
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
        let records = try consents.map { c in
            try V.record(Data(input().utf8), for: call, expectedSlot: c.slot)
        }
        let submitted = V.Record(consent: consents[own], signature: signature, accepted: now-100)
        let binding = try V.verify(call, records, ownSlot: slot, submitted: V.envelope(call, submitted),
                                   now: now, waitRemaining: 50_000, leaseRemaining: 34_900)
        send(binding.transcript.base64EncodedString())
        send(try V.generation(binding.transcript, number: 1).base64EncodedString())
        try owner.start(binding)
        for _ in 0..<512 {
            let cmd = try input()
            switch cmd {
            case "end":
                guard owner.stage == .matched else { throw Stop.invalid }
                send("done")
                return
            case "step": break
            case "grant": try owner.startGeneration()
            default:
                guard let wire = Data(base64Encoded: cmd), !wire.isEmpty,
                      wire.count <= 8192, wire.base64EncodedString() == cmd else { throw Stop.invalid }
                try owner.receive(wire)
            }
            if owner.stage == .connecting { try owner.step() }
            if owner.stage == .verified { try owner.confirm() }
            if owner.stage != .connecting { try owner.process() }
            while true {
                let bytes = try owner.drain(limit: 1024)
                if bytes.isEmpty { break }
                send(bytes.base64EncodedString())
            }
            send("." + String(describing: owner.stage))
        }
        throw Stop.invalid
    }
}
