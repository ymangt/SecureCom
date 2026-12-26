import CryptoKit
import Foundation
import XCTest

final class PeerBoundaryTests: XCTestCase {
    typealias V = ApprovalV3

    func testIndependentComparisonBeforeSignature() throws {
        let f = try TestCall()
        let domain = try V.field(f.call.approvalOrigin) + V.field(f.call.mediaOrigin)
        var anchor = try V.field("SecureCom pair v1") + V.field(domain)
        anchor += try Data([1]) + V.field(f.call.devices[0])
        anchor += try Data([2]) + V.field(f.call.devices[1])
        let compared = V.hash(anchor)
        for i in 0...1 {
            func check(_ call: V.Call, _ saved: Data) throws {
                try V.checkPair(call, compared: saved, ownSlot: UInt8(i+1), ownKey: f.call.devices[i])
            }
            try check(f.call, compared)
            XCTAssertThrowsError(try check(f.call, Data()))
            var changed = f.call
            changed.devices[1-i] = try MLDSA65.PrivateKey().publicKey.rawRepresentation
            XCTAssertThrowsError(try check(changed, compared))
            changed = f.call
            changed.mediaOrigin += ".other"
            XCTAssertThrowsError(try check(changed, compared))
            changed = f.call
            changed.devices.swapAt(0,1)
            XCTAssertThrowsError(try check(changed, compared))
        }
    }

    func testReceiptDecoderBothRolesAndMalformedEnvelopes() throws {
        let f = try TestCall()
        for r in f.records {
            let c = r.consent
            let values: [String: Any] = [
                "protocol":"sc3", "suite":V.wireSuite, "callID":f.call.id, "slot":Int(c.slot),
                "challengeID":c.challenge, "issuedAt":c.issued, "expires":c.expiry,
                "nonce":V.base64URL(c.nonce), "spki":c.spki.base64EncodedString(),
                "mlDsaSignature":r.signature.base64EncodedString(), "acceptedAt":r.accepted
            ]
            let json = try JSONSerialization.data(withJSONObject: values, options:[.sortedKeys,.withoutEscapingSlashes])
            func read(_ bytes: Data) throws -> V.Record {
                try V.record(bytes, for: f.call, expectedSlot: c.slot)
            }
            let expected = try V.envelope(f.call, r)
            for size in [json.count,16_383,16_384] {
                let decoded = try read(json + Data(repeating: 32, count: size-json.count))
                XCTAssertTrue(try V.envelope(f.call, decoded) == expected)
            }
            XCTAssertThrowsError(try read(json + Data(repeating: 32, count: 16_385-json.count)))
            XCTAssertThrowsError(try read(Data([0xff]) + json))
            let text = String(decoding: json, as: UTF8.self)
            XCTAssertThrowsError(try read(Data((text.dropLast() + ",  }").utf8)))
            for field in [#""slot":1,"#, #""slo\u0074":1,"#, #""ignored":true,"#, #""extra":0,"#] {
                XCTAssertThrowsError(try read(Data(("{" + field + text.dropFirst()).utf8)))
            }
            for replacement in ["1.0","1e0","null","-1","0","\(3-c.slot)"] {
                let bad = text.replacingOccurrences(of: "\"slot\":\(c.slot)", with: "\"slot\":" + replacement)
                XCTAssertThrowsError(try read(Data(bad.utf8)))
            }
            for (key, value) in [("protocol","sc2"),("suite",V.suite == 2 ? "0001" : "0002"),("nonce","Q=="),
                                 ("spki","AA=="),("mlDsaSignature",""),("callID",c.challenge)] {
                var changed = values
                changed[key] = value
                let bytes = try JSONSerialization.data(withJSONObject: changed)
                XCTAssertThrowsError(try read(bytes))
            }
        }
    }

    func testDeadlineEdgesAndNoClockExtension() throws {
        let observed = ContinuousClock.now
        let f = try TestCall(clock:{ observed.advanced(by:.milliseconds(1)) })
        let c = f.records[0].consent
        try V.checkChallenge(c, now:c.issued-5000)
        XCTAssertThrowsError(try V.checkChallenge(c, now:c.issued-5001))
        try V.checkChallenge(c, now:c.expiry-1)
        for now in [c.expiry,c.expiry+1] { XCTAssertThrowsError(try V.checkChallenge(c, now:now)) }
        var records = f.records
        records[1].accepted = f.now + 5000
        let binding = try V.verify(f.call, records, ownSlot:1, submitted:f.submitted[0],
                                   now:f.now, waitRemaining:1, leaseRemaining:1, observedAt:observed)
        XCTAssertEqual(binding.deadline, observed.advanced(by:.milliseconds(1)))
        XCTAssertThrowsError(try f.a.start(binding)) { XCTAssertEqual($0 as? PeerHarness.Failure, .expired) }
        XCTAssertEqual(f.a.stage, .closed)
    }

    func testExpiryDuringAcceptanceAndBeforeComparison() throws {
        final class ClockBox { var now = ContinuousClock.now }
        for stage in 0...2 {
            let clock = ClockBox()
            let f = try TestCall(clock:{clock.now})
            try f.start()
            if stage>0 { try f.handshake(); try f.confirm() }
            if stage>1 { try f.match() }
            clock.now = clock.now.advanced(by:.seconds(35))
            XCTAssertThrowsError(try {
                if stage == 0 { try f.a.step() }
                if stage == 1 { try f.a.startGeneration() }
                if stage == 2 { try f.a.checkAgreement(with:f.b) }
            }()) { XCTAssertEqual($0 as? PeerHarness.Failure, .expired) }
            XCTAssertEqual(f.a.stage, .closed)
        }
    }

    func testGrantOrderingBothInitiatorsAndBothApprovalOrders() throws {
        for initiator in UInt8(1)...2 {
            for first in UInt8(1)...2 {
                let f = try TestCall(initiator:initiator,first:first)
                try f.start()
                try f.handshake()
                let (client,server) = initiator == 1 ? (f.a,f.b) : (f.b,f.a)
                try client.confirm()
                try server.confirm()
                try f.transfer(client,server)
                try server.process()
                try f.transfer(server,client)
                try client.process()
                XCTAssertEqual(client.stage,.accepted)
                try client.startGeneration()
                // ACCEPT and START may now arrive together before the responder's grant.
                try f.transfer(client,server)
                try server.process()
                XCTAssertEqual(server.stage,.accepted)
                XCTAssertTrue(try server.drain().isEmpty)
                try server.startGeneration()
                try f.transfer(server,client)
                try client.process()
                try f.a.checkAgreement(with:f.b)
            }
        }
    }

    func testSplitControlAndEOF() throws {
        for cut in [1,2,3,8,39,40] {
            let f = try TestCall()
            try f.start()
            try f.handshake()
            try f.confirm()
            let start = try V.field(Data([3,1,0,0,0,1]) + f.binding(1).transcript + Data([0]))
            try f.a.sendFixture(start.prefix(cut))
            try f.transfer(f.a,f.b)
            try f.b.process()
            XCTAssertEqual(f.b.stage,.accepted)
            try f.b.startGeneration()
            XCTAssertTrue(try f.b.drain().isEmpty)
            try f.a.sendFixture(start.suffix(from:cut))
            try f.transfer(f.a,f.b)
            try f.b.process()
            XCTAssertEqual(f.b.stage,.matched)
            XCTAssertThrowsError(try f.b.endOfStream())
            XCTAssertThrowsError(try f.a.checkAgreement(with:f.b))
        }
    }

    func testUnexpectedControlAndEarlyEOF() throws {
        for mode in 0...5 {
            let f = try TestCall()
            try f.start()
            if mode==0 {
                try f.a.step()
                try f.b.receive(f.a.drain(limit:3))
                try f.b.step()
                XCTAssertThrowsError(try f.b.endOfStream())
            } else {
                try f.handshake()
                try f.confirm()
                var start = try V.field(Data([3,1,0,0,0,1]) + f.binding(1).transcript + Data([0]))
                switch mode {
                case 1: start += start
                case 2: start[3] = 2
                case 3: start[7] = 2
                case 4: start[1] = 0
                default: start[20] ^= 1
                }
                try f.a.sendFixture(start)
                try f.transfer(f.a,f.b)
                XCTAssertThrowsError(try f.b.process())
            }
            XCTAssertEqual(f.b.stage,.closed)
            XCTAssertThrowsError(try f.a.checkAgreement(with:f.b))
        }
    }

    func testRepeatedCredentialCannotAuthorizeAnotherCall() throws {
        for initiator in UInt8(1)...2 {
            var f = try TestCall(initiator:initiator)
            try f.start()
            try f.handshake()
            try f.confirm()
            try f.match()
            try f.a.checkAgreement(with:f.b)
            f.call.id = UUID().uuidString.lowercased()
            XCTAssertThrowsError(try f.binding(1))
            XCTAssertThrowsError(try f.binding(2))
            // Even newly signed records for a different call do not revive a consumed owner.
            for i in 0...1 {
                let message = try V.message(f.call, f.records[i].consent)
                f.records[i].signature = try f.keys[i].signature(for:message)
            }
            let bytes = try V.envelope(f.call,f.records[0])
            let valid = try V.verify(f.call,f.records,ownSlot:1,submitted:bytes,now:f.now,
                                     waitRemaining:1000,leaseRemaining:1000)
            XCTAssertThrowsError(try f.a.start(valid))
        }
    }
}
