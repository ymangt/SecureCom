import CryptoKit
import Foundation
import XCTest

final class ApprovalV3Tests: XCTestCase {
    typealias V = ApprovalV3

    // Independent Node and Python encoders, fixed public byte patterns only.
    func testFixedV3ApprovalEncoding() throws {
        func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        func id(_ value: UInt8) -> String { "00000000-0000-4000-8000-00000000000\(value)" }
        let call = V.Call(approvalOrigin: "https://approval.invalid", mediaOrigin: "wss://media.invalid",
                          id: "11111111-1111-4111-8111-111111111111", initiator: 2,
                          participants: [id(1), id(2)],
                          devices: [Data(repeating: 1, count: 1952), Data(repeating: 2, count: 1952)])
        #if SC_M1_FIXTURE
        XCTAssertEqual(try hex(V.context(call)), "acd556c1f78ae45ea858a3bdda2214f3cec99132aec764f1316e0cee788c6fb5")
        let expected = ["829e89e320f73fcebcd2acbba607a89e3bd632d7f901a6baba261366f501a4cf",
                        "3beadbd0b693c3c4af6504af404de218fafcbac8b3695636e8c648fe726abbc7"]
        #else
        XCTAssertEqual(try hex(V.context(call)), "62373faf0f17b234373183501e7cfadb1f67e14f97bbc37ac62b707fc56500f7")
        let expected = ["5345f31ff542d33e1be50c7f2e41fddac41dec03ff6af97610d87b9febf3654d",
                        "03016155ce7430add68263c00d1d1d80b7e75f9dc59d105f3fd249edf4000395"]
        #endif
        for slot in UInt8(1)...2 {
            let consent = V.Consent(slot: slot, challenge: id(slot+2),
                                    issued: 1_800_000_000_000, expiry: 1_800_000_060_000,
                                    nonce: Data(repeating: slot, count: 32),
                                    spki: V.prefix + Data(repeating: slot+2, count: 1952))
            XCTAssertEqual(try hex(V.hash(V.message(call, consent))), expected[Int(slot)-1])
        }
    }

    func testBothApprovalsAndMediaContext() throws {
        let f = try TestCall()
        let binding = try f.binding(1)
        XCTAssertTrue(try f.binding(2).transcript == binding.transcript)
        for i in 0...1 {
            let message = try V.message(f.call, f.records[i].consent)
            XCTAssertEqual(message.count, 224)
            XCTAssertEqual(message.filter { $0 == 10 }.count, 1)
            XCTAssertFalse(message.last == 10)
            XCTAssertEqual(f.records[i].signature.count, 3309)
            XCTAssertEqual(f.submitted[i].count, 5513)
            XCTAssertEqual(f.records[i].consent.spki.count, 1974)
        }
        let g = try V.generation(binding.transcript, number: 1)
        XCTAssertFalse(try V.generation(binding.transcript, number: 2) == g)
        XCTAssertFalse(try V.generation(binding.transcript, number: 1,
                                       recovery: UUID().uuidString.lowercased()) == g)
        XCTAssertThrowsError(try V.generation(binding.transcript, number: 0))
    }

    func testOneChangedFieldAtATime() throws {
        let f = try TestCall()
        let changes: [(inout V.Call) -> Void] = [
            { $0.approvalOrigin += "x" }, { $0.mediaOrigin += "x" },
            { $0.id = UUID().uuidString.lowercased() }, { $0.initiator = 2 }, { $0.suite = V.suite == 2 ? 1 : 2 },
            { $0.participants.swapAt(0, 1) }, { $0.participants.append($0.id) },
            { $0.participants[1] = $0.id }, { $0.devices[1][123] ^= 1 },
            { $0.devices.swapAt(0,1) }, { $0.devices[0] = $0.devices[1] }, { $0.devices.removeLast() }
        ]
        for (i, mutate) in changes.enumerated() {
            var changed = f
            mutate(&changed.call)
            XCTAssertThrowsError(try changed.binding(1), "call mutation \(i)")
        }
        let mutations: [(inout V.Record) -> Void] = [
            { $0.consent.slot = 1 }, { $0.consent.challenge = UUID().uuidString.lowercased() },
            { $0.consent.issued -= 1; $0.consent.expiry -= 1 }, { $0.consent.expiry += 1 },
            { $0.consent.nonce[0] ^= 1 }, { $0.consent.nonce.removeLast() },
            { $0.consent.spki[0] ^= 1 }, { $0.consent.spki[40] ^= 1 },
            { $0.consent.spki.append(0) }, { $0.consent.spki = f.a.spki },
            { $0.consent.spki = V.prefix + f.call.devices[1] },
            { $0.signature.removeLast() }, { $0.signature[50] ^= 1 },
            { $0.consent.issued = .max }, { $0.accepted = $0.consent.issued - 1 },
            { $0.accepted = $0.consent.expiry }, { $0.accepted = f.now + 5001 }
        ]
        for (i, mutate) in mutations.enumerated() {
            var changed = f
            mutate(&changed.records[1])
            XCTAssertThrowsError(try changed.binding(1), "record mutation \(i)")
        }
        let own = try V.message(f.call, f.records[0].consent)
        var changed = f
        changed.records[0].signature = try f.keys[0].signature(for: own + Data([10]))
        XCTAssertThrowsError(try changed.binding(2))
        XCTAssertThrowsError(try V.verify(f.call, f.records, ownSlot: 1, submitted: f.submitted[1],
                                          now: f.now, waitRemaining: 1, leaseRemaining: 1))
    }

    func testAlreadyConsumedChallengeAndDeadlines() throws {
        var f = try TestCall()
        f.records[0].consent.issued = f.now - 61_000
        f.records[0].consent.expiry = f.now - 1000
        f.records[0].accepted = f.now - 60_499
        f.records[0].signature = try f.keys[0].signature(for: V.message(f.call, f.records[0].consent))
        func check(_ now: UInt64, wait: UInt64 = 1, lease: UInt64 = 1) throws {
            _ = try V.verify(f.call, f.records, ownSlot: 2, submitted: f.submitted[1],
                             now: now, waitRemaining: wait, leaseRemaining: lease)
        }
        try check(f.now)
        try check(f.now + 34_499)
        XCTAssertThrowsError(try check(f.now + 34_500))
        XCTAssertThrowsError(try check(f.now, wait: 0))
        XCTAssertThrowsError(try check(f.now, lease: 0))
        f.records[0].accepted -= 1
        XCTAssertThrowsError(try check(f.now))
    }

    func testCanonicalBytesAndIdentifierBoundaries() throws {
        let valid = "aabbccdd-1234-4678-9234-001122334455"
        XCTAssertEqual(try V.uuid(valid).count, 16)
        for text in [valid.uppercased(), valid + " ", valid.replacingOccurrences(of: "-4", with: "-1"),
                     valid.replacingOccurrences(of: "-9", with: "-0")] {
            XCTAssertThrowsError(try V.uuid(text))
        }
        XCTAssertEqual(try V.decode("/w==", count: 1), Data([255]))
        XCTAssertEqual(try V.decode("_w", count: 1, url: true), Data([255]))
        for text in ["/x==", "/w", "/w==\n", "_w==", "/w== "] {
            XCTAssertThrowsError(try V.decode(text, count: 1))
        }
        for text in ["_w==", "/w", "_x", "_w\n"] {
            XCTAssertThrowsError(try V.decode(text, count: 1, url: true))
        }
        XCTAssertThrowsError(try V.field(Data(count: 65536)))
    }

    // RFC 5869 appendix A.1. An independent primitive check, not the media schedule.
    func testPublishedHKDFVector() {
        let output = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(repeating: 11, count: 22)),
                                             salt: Data(UInt8(0)...12), info: Data(UInt8(240)...249),
                                             outputByteCount: 42)
        let hex = output.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    }
}
