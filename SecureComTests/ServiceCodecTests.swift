import CryptoKit
import Foundation
import XCTest
@testable import SecureCom

#if targetEnvironment(simulator)
@MainActor
final class ServiceCodecTests: XCTestCase {
    let call = "c15fc108-df78-4818-a76a-000000000010"
    let john = "c15fc108-df78-4818-a76a-000000000011"
    let mark = "c15fc108-df78-4818-a76a-000000000012"
    let challenge = "c15fc108-df78-4818-a76a-000000000013"
    let request = "c15fc108-df78-4818-a76a-000000000014"
    let session = "c15fc108-df78-4818-a76a-000000000015"
    let recovery = "c15fc108-df78-4818-a76a-000000000016"
    let deployment = CallDeployment.standard
    let prefix = Data([48,130,7,178,48,11,6,9,96,134,72,1,101,3,4,3,18,3,130,7,161,0])
    var spki: Data { prefix + Data(repeating: 255, count: 1952) }
    var sig: Data { Data(repeating: 255, count: 3309) }
    var active: String {
        """
        {"protocol":"sc3","suite":"0002","callID":"\(call)","initiator":"Mark","ended":false,
         "results":{"John":{"mlDsa":"verified","ecdsa":"invalid"},"Mark":{"mlDsa":"pending","ecdsa":"pending"}},
         "descriptor":{"callID":"\(call)","initiatorSlot":2,"participant1":"\(john)","participant2":"\(mark)"},
         "roomAccess":false,"acceptedSlots":[1],"approvalRemainingMs":59999}
        """
    }
    var header: String { #""protocol":"sc3","suite":"0002","callID":"\#(call)""# }
    var record: String {
        """
        {\(header),"slot":1,"challengeID":"\(challenge)","issuedAt":1000,"expires":61000,
        "nonce":"\(String(repeating: "A", count: 43))","spki":"\(spki.base64EncodedString())",
        "mlDsaSignature":"\(sig.base64EncodedString())","acceptedAt":2000}
        """
    }
    func decode(_ json: String, for request: V3Request = .state()) throws -> V3Reply {
        try request.decode(Data(json.utf8), profile: deployment)
    }

    func testWireLimitsExactNumbersAndDuplicateNamesBeforeDecoding() throws {
        for count in [16383,16384,16385] {
            let body = Data("{}".utf8) + Data(repeating: 32, count: count-2)
            if count <= 16384 { XCTAssertNoThrow(try WireJSON.parse(body)) }
            else { XCTAssertThrowsError(try WireJSON.parse(body)) }
        }
        XCTAssertNoThrow(try WireJSON.parse(Data(#"{"int":9007199254740991,"n":0,"array":[true,false],"s":"A\u0042\n"}"#.utf8)))
        for text in ["", "null", "-0", "01", "1e+0", "1.00", "9007199254740992", "NaN", "truefalse",
                     "{}[]", #"{"slot":1,"slot":2}"#, #"{"x":{"slot":1,"slo\u0074":1}}"#,
                     #"{"x":null}"#, #"{"x":1,}"#, "[0,]", #"{"bad":"\ud800"}"#,
                     #"{"x":"未"}"#, #"{"x":"bad\p"}"#, "[[[[[[[0]]]]]]]"] {
            XCTAssertThrowsError(try WireJSON.parse(Data(text.utf8)), text)
        }
        XCTAssertThrowsError(try WireJSON.parse(Data([123,34,255,34,58,49,125])))
    }

    func testDescriptorAndAcceptedSlotsCannotContradictView() throws {
        guard case .view(let view) = try decode(active) else { return XCTFail() }
        XCTAssertEqual(view.descriptor?.participants, [john, mark])
        XCTAssertEqual(view.descriptor?.initiatorSlot, 2)
        XCTAssertEqual(view.acceptedSlots, [1])
        XCTAssertFalse(view.state.roomAccess)
        XCTAssertThrowsError(try decode(active, for: .state(callID: session)))
        let idle = #"{"protocol":"sc3","suite":"0002","results":{},"roomAccess":false,"ended":false}"#
        XCTAssertNoThrow(try decode(idle))
        XCTAssertThrowsError(try decode(idle, for: .call))
        XCTAssertThrowsError(try decode(idle, for: .state(callID: call)))
        for (original, mutation) in [
            ("sc3","sc2"), ("0002","0001"), ("\"ended\":","\"unknown\":0,\"ended\":"),
            ("\"initiatorSlot\":2","\"initiatorSlot\":1"), ("\"initiatorSlot\":2","\"initiatorSlot\":2.0"),
            ("\"roomAccess\":false","\"roomAccess\":true"), ("\"Mark\":{","\"Eve\":{"),
            ("\"Mark\":{","\"Mark\":{\"extra\":false,"), ("[1]","[2]"), ("[1]","[1,1]"), ("[1]","[2,1]"),
            ("[1]","[\"1\"]"), ("[1]","[1,2]"), ("59999","60001"),
            (john,mark), (john,call), (john,john.uppercased()),
            (john,john.replacingOccurrences(of:"4818",with:"1818")),
            (mark,mark.replacingOccurrences(of:"a76a",with:"f76a")),
            ("\"descriptor\":{","\"descriptor\":{\"injected\":false,"),
            ("\"participant2\":","\"participant\\u0032\":\"\(mark)\",\"participant2\":")
        ] {
            let changed = active.replacingOccurrences(of: original, with: mutation)
            XCTAssertNotEqual(changed, active)
            XCTAssertThrowsError(try decode(changed), mutation)
        }
    }

    func testDirectoryAndSingleReceiptAreNeverViews() throws {
        let key = Data(repeating: 18, count: 1952).base64EncodedString()
        let json = """
        {"protocol":"sc3","suite":"0002","approvalOrigin":"http://localhost:8787",
         "mediaOrigin":"ws://127.0.0.1:7880","entries":[{"slot":1,"mlDsaPublicKey":"\(key)"}]}
        """
        guard case .directory(let directory) = try decode(json, for: .directory) else { return XCTFail() }
        XCTAssertEqual(directory.entries.count, 1)
        for (old, replacement) in [("localhost","other"), ("8787","8788"), ("7880","7881"),
                                   ("\"slot\":1","\"slot\":3"), ("\"slot\":1","\"slot\":1,\"session\":\"x\""),
                                   (key,key+"=")] {
            XCTAssertThrowsError(try decode(json.replacingOccurrences(of:old,with:replacement), for: .directory))
        }
        let route = V3Request.approvalRecord(callID: call, slot: 1)
        guard case .record(let one) = try decode(record, for: route) else { return XCTFail() }
        XCTAssertTrue(one.wire == Data(record.utf8))
        XCTAssertEqual(one.slot, 1)
        XCTAssertEqual(one.signature.count, 3309)
        XCTAssertThrowsError(try decode(record))
        XCTAssertThrowsError(try decode(active, for: route))
        XCTAssertThrowsError(try decode(record, for: .approvalRecord(callID: call, slot: 2)))
        for (old,new) in [("2000","61000"),("61000","61001"),(challenge,call),("1000,","1000.0,"),
                          ("\"slot\":","\"verified\":true,\"slot\":"),(spki.base64EncodedString(),"AAAA")] {
            XCTAssertThrowsError(try decode(record.replacingOccurrences(of: old, with: new), for: route))
        }
    }

    func testChallengeShapeAndCanonicalPublicKeyBeforeApproval() throws {
        let nonce = String(repeating: "A", count: 43)
        let payload = "SecureCom approval v3\\n" + String(repeating: "A", count: 202)
        let valid = """
        {\(header),"challengeID":"\(challenge)","issuedAt":1000,"expires":61000,
        "nonce":"\(nonce)","payload":"\(payload)"}
        """
        let route = V3Request.challenge(callID: call, spki: spki)
        guard case .challenge(let issued) = try decode(valid, for: route) else { return XCTFail() }
        XCTAssertEqual(issued.callID, call)
        XCTAssertEqual(issued.challengeID, challenge)
        XCTAssertEqual(issued.issuedAt, 1000)
        XCTAssertEqual(issued.expires, 61000)
        XCTAssertEqual(issued.payload.utf8.count, 224)
        XCTAssertEqual(issued.nonce, Data(repeating: 0, count: 32))
        for (from, to) in [(challenge, call), (call, john), (challenge, challenge.uppercased()),
                           ("\":1000,", "\":0,"), ("61000,", "60999,"), ("61000,", "61001,"),
                           ("\"\(nonce)\"", "\"\(nonce)=\""), ("\"\(nonce)\"", "\"\(nonce.dropLast())B\""),
                           (payload, payload + "\\n"), (payload, String(payload.dropLast())),
                           (payload, payload + "="), (payload, payload.replacingOccurrences(of: "v3", with: "v2")),
                           ("\"payload\":", "\"payl\\u006fad\":\"other\",\"payload\":")] {
            let changed = valid.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, valid)
            XCTAssertThrowsError(try decode(changed, for: route))
        }
        for index in prefix.indices {
            var changed = spki
            changed[index] ^= 1
            XCTAssertThrowsError(try V3Request.challenge(callID: call, spki: changed).body())
            XCTAssertThrowsError(try decode(record.replacingOccurrences(of: spki.base64EncodedString(),
                                                                        with: changed.base64EncodedString()),
                                            for: .approvalRecord(callID: call, slot: 1)))
        }
        let optional = try P256.Signing.PrivateKey().signature(for: Data("other".utf8)).derRepresentation
        let routeWithOptional = V3Request.approve(callID: call, challengeID: challenge, signature: sig, optional: optional)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: routeWithOptional.body()) as? [String: Any])
        XCTAssertEqual(fields["ecdsaSignature"] as? String, optional.base64EncodedString())
        guard case .view(let view) = try decode(active, for: routeWithOptional) else { return XCTFail() }
        XCTAssertEqual(view.state.results["John"], ApprovalResult(mlDsa: .verified, ecdsa: .invalid))
        for invalid in [Data(), Data(optional.dropLast()), optional + Data([0]), Data(repeating: 0, count: 70)] {
            XCTAssertThrowsError(try V3Request.approve(callID: call, challengeID: challenge, signature: sig,
                                                      optional: invalid).body())
        }
    }

    var authorized: String {
        active.replacingOccurrences(of: "\"mlDsa\":\"pending\"", with: "\"mlDsa\":\"verified\"")
            .replacingOccurrences(of: "\"roomAccess\":false", with: "\"roomAccess\":true")
            .replacingOccurrences(of: "[1],\"approvalRemainingMs\":59999", with: "[1,2],\"audioLeaseRemainingMs\":35000")
    }

    func testActiveReadAndRenewalRemainBoundToTheirSessionAndRecovery() throws {
        guard case .view(let base) = try decode(authorized) else { return XCTFail() }
        XCTAssertEqual(base.acceptedSlots, [1,2])
        XCTAssertEqual(base.state.audioLeaseRemainingMs, 35000)
        let current = #"{"audioSessionCurrent":true,"audioLeaseRenewed":true,"audioPresenceReady":true,"#
        let fields = #""recoveryID":"\#(recovery)","awaitingAudio":["Mark"],"#
        let renewing = current + fields + authorized.dropFirst()
        let read = V3Request.state(callID: call, session: session)
        let renew = V3Request.state(callID: call, session: session, renew: true, recoveryID: recovery)
        XCTAssertThrowsError(try V3Request.state(session: session).body())
        XCTAssertThrowsError(try V3Request.state(callID: call, session: call).body())
        XCTAssertThrowsError(try V3Request.state(callID: call, session: session, renew: true, recoveryID: session).body())
        XCTAssertThrowsError(try decode(renewing, for: read))
        XCTAssertThrowsError(try decode(renewing, for: .state(callID:call, session:session, renew:true)))
        XCTAssertThrowsError(try decode(renewing))
        XCTAssertThrowsError(try decode(authorized, for: read))
        guard case .view(let view) = try decode(renewing, for: renew) else { return XCTFail() }
        XCTAssertEqual(view.state.recoveryID, recovery)
        XCTAssertEqual(view.state.awaitingAudio, ["Mark"])
        XCTAssertNil(view.state.missingAudio)
        XCTAssertEqual(view.state.audioSessionCurrent, true)
        XCTAssertEqual(view.audioPresenceReady, true)
        XCTAssertEqual(view.state.audioLeaseRenewed, true)
        let unrenewed = renewing.replacingOccurrences(of: "\"audioLeaseRenewed\":true", with: "\"audioLeaseRenewed\":false")
        XCTAssertNoThrow(try decode(unrenewed, for: read))
        let present = #"{"audioSessionCurrent":true,"audioLeaseRenewed":false,"audioPresenceReady":true,"# + authorized.dropFirst()
        guard case .view(let held) = try decode(present, for: read) else { return XCTFail() }
        XCTAssertEqual(held.audioPresenceReady, true)
        XCTAssertNil(base.audioPresenceReady)
        XCTAssertThrowsError(try decode(present))
        for (from, to) in [(#""audioPresenceReady":true,"#, ""),
                           (#""audioPresenceReady":true"#, #""audioPresenceReady":1"#),
                           (#""audioSessionCurrent":true"#, #""audioSessionCurrent":false"#)] {
            XCTAssertThrowsError(try decode(present.replacingOccurrences(of: from, with: to), for: read))
        }
        let gap = renewing.replacingOccurrences(of: #""audioPresenceReady":true"#, with: #""audioPresenceReady":false"#)
        XCTAssertThrowsError(try decode(gap, for: renew))
        let missing = unrenewed.replacingOccurrences(of: #""audioPresenceReady":true"#,
                                                      with: #""audioPresenceReady":true,"missingAudio":["Mark"]"#)
        XCTAssertThrowsError(try decode(missing, for: read))
        let waiting = missing.replacingOccurrences(of: #""audioPresenceReady":true"#, with: #""audioPresenceReady":false"#)
        guard case .view(let lost) = try decode(waiting, for: read) else { return XCTFail() }
        XCTAssertEqual(lost.state.missingAudio, ["Mark"])
        for (from, to) in [(recovery, session), (recovery, john), (recovery, challenge),
                           ("[1,2]", "[2,1]"), ("[1,2]", "[1,1]"), ("35000", "35001"), ("35000", "0"),
                           ("[\"Mark\"]", "[\"Mark\",\"Mark\"]"), ("[\"Mark\"]", "[\"Unknown\"]"),
                           ("\"audioSessionCurrent\":true", "\"audioSessionCurrent\":false")] {
            let changed = renewing.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, renewing)
            XCTAssertThrowsError(try decode(changed, for: renew))
        }
    }

    func testUnansweredInvitationIsAServiceExpiryWithoutAudioOrApproval() throws {
        let body = """
        {\(header),"ended":true,"roomAccess":false,"initiator":"John","termination":{"reason":"invitationExpired"},
         "results":{"John":{"mlDsa":"pending","ecdsa":"pending"},"Mark":{"mlDsa":"pending","ecdsa":"pending"}}}
        """
        guard case .view(let view) = try decode(body) else { return XCTFail() }
        XCTAssertEqual(view.state.termination?.reason, .invitationExpired)
        XCTAssertNil(view.state.termination?.by)
        XCTAssertEqual(view.state.termination?.reason.outcome, "unanswered invitation expired")
        XCTAssertNil(view.descriptor)
        XCTAssertNil(view.state.audioLeaseRemainingMs)
        XCTAssertTrue(view.acceptedSlots.isEmpty)
        for (original, replacement) in [
            (#""invitationExpired""#, #""invitationExpired","by":"John""#),
            (#""mlDsa":"pending""#, #""mlDsa":"verified""#),
            (#""roomAccess":false"#, #""roomAccess":true"#),
            (#""roomAccess":false"#, #""roomAccess":false,"roomClosurePending":true"#)
        ] {
            XCTAssertThrowsError(try decode(body.replacingOccurrences(of: original, with: replacement)))
        }
    }

    func testTerminalReplyPreservesReasonAndRejectsLiveFields() throws {
        let route = V3Request.hangup(callID: call, action: .cancel)
        func terminal(_ reason: String) -> String {
            """
            {\(header),"ended":true,"roomAccess":false,"initiator":"Mark","termination":{\(reason)},
            "results":{"John":{"mlDsa":"verified","ecdsa":"missing"},"Mark":{"mlDsa":"pending","ecdsa":"pending"}},
            "roomClosurePending":true,"participantRemovalPending":true}
            """
        }
        for (reason, user): (CallEndReason, Person?) in [(.approvalExpired, nil), (.reconnectExpired, nil),
            (.canceled, .mark), (.declined, .john), (.withdrew, .john), (.hungUp, .mark)] {
            let actor = user.map { ",\"by\":\"\($0.rawValue)\"" } ?? ""
            let body = terminal("\"reason\":\"\(reason.rawValue)\"" + actor)
            guard case .view(let reply) = try decode(body, for: route) else { return XCTFail() }
            XCTAssertEqual(reply.state.termination?.by, user)
            XCTAssertEqual(reply.state.termination?.reason, reason)
            XCTAssertEqual(reply.state.roomClosurePending, true)
            XCTAssertEqual(reply.state.participantRemovalPending, true)
            XCTAssertFalse(reply.state.roomAccess)
            XCTAssertNil(reply.descriptor)
            XCTAssertTrue(reply.acceptedSlots.isEmpty)
        }
        XCTAssertThrowsError(try decode(active, for: route))
        for reason in [#""reason":"declined""#, #""reason":"approvalExpired","by":"Mark""#,
                       #""reason":"invalid","by":"Mark""#, #""reason":"withdrew","by":"Eve""#] {
            XCTAssertThrowsError(try decode(terminal(reason), for: route))
        }
        let ended = terminal(#""reason":"canceled","by":"Mark""#)
        XCTAssertThrowsError(try decode(ended.replacingOccurrences(of: "false", with: "true"), for: route))
        XCTAssertThrowsError(try decode("{\"acceptedSlots\":[1]," + ended.dropFirst(), for: route))
    }

    func testTokenAudienceUsesFrozenValuesAndNeverRedirectsMedia() throws {
        let credentials = """
        {\(header),"url":"ws://localhost:7880","token":"opaque.test.value","presenceID":"\(session)",
        "requestID":"\(request)","room":"securecom-\(call)","participant":"\(john)","recoveryID":"\(recovery)"}
        """
        let route = V3Request.token(callID: call, requestID: request, participant: john)
        guard case .credentials(let token) = try decode(credentials, for: route) else { return XCTFail() }
        XCTAssertEqual(token.url, deployment.media)
        XCTAssertEqual(token.presenceID, session)
        XCTAssertEqual(token.recoveryID, recovery)
        XCTAssertEqual(token.participant, john)
        for (from,to) in [(john, mark), (request, challenge), (recovery, session), (session, john),
                          ("securecom-", "elsewhere-"), ("localhost", "other"), ("7880", "7881"),
                          ("ws://", "wss://"), ("7880", "7880/"), ("opaque.test.value", ""),
                          ("opaque.test.value", "line\\nbreak")] {
            let changed = credentials.replacingOccurrences(of: from, with: to)
            XCTAssertNotEqual(changed, credentials)
            XCTAssertThrowsError(try decode(changed, for: route))
        }
    }

    func testLastRelaySequenceDoesNotWrap() throws {
        let last = V3Request.relayPull(callID: call, after: .max - 1)
        let end = V3Request.relayPull(callID: call, after: .max)
        let response = "{\(header),\"data\":\"AA==\",\"seq\":4294967295}"
        XCTAssertNoThrow(try decode(response, for: last))
        for next in ["0", "1", "4294967295", "4294967296", "9007199254740991"] {
            XCTAssertThrowsError(try decode(response.replacingOccurrences(of: "4294967295", with: next), for: end))
        }
        XCTAssertNoThrow(try decode("{\(header),\"idle\":true}", for: end))
    }

    func testTypedRequestsAndBoundedRelay() throws {
        let chunk = Data(repeating: 255, count: 8192)
        let push = V3Request.relayPush(callID: call, seq: 1, data: chunk)
        let pull = V3Request.relayPull(callID: call, after: 0)
        let cases: [V3Request] = [
            .directory, .state(), .call, .state(callID:call, session:session, renew:true, recoveryID:recovery),
            .challenge(callID:call, spki:spki),
            .approve(callID:call, challengeID:challenge, signature:sig, optional:nil),
            .approvalRecord(callID:call, slot:2), push, pull,
            .token(callID:call, requestID:request, participant:john), .hangup(callID:call, action:.cancel)
        ]
        for route in cases {
            let data = try route.body()
            XCTAssertLessThanOrEqual(data.count, 16_384)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\\/"))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(fields["protocol"] as? String, "sc3")
            XCTAssertEqual(fields["suite"] as? String, "0002")
            if let id = fields["callID"] { XCTAssertEqual(id as? String, call) }
            switch route {
            case .challenge: XCTAssertEqual((fields["spki"] as? String)?.count, 2632)
            case .approve: XCTAssertEqual((fields["mlDsaSignature"] as? String)?.count, 4412)
            case .relayPush:
                XCTAssertEqual((fields["data"] as? String)?.count, 10924)
                XCTAssertEqual(fields["seq"] as? Int, 1)
            case .token: XCTAssertEqual(fields["requestID"] as? String, request)
            case .state(_, _, true, _): XCTAssertEqual(fields["audioCall"] as? String, call)
            default: break
            }
        }
        let wire = "{\(header),\"seq\":1,\"data\":\"\(chunk.base64EncodedString())\"}"
        guard case .chunk(let seq, let bytes) = try decode(wire, for:pull) else { return XCTFail() }
        XCTAssertEqual(seq, 1)
        XCTAssertTrue(bytes == chunk)
        XCTAssertNoThrow(try decode("{\(header),\"idle\":true}", for:pull))
        XCTAssertNoThrow(try decode("{\(header),\"acceptedThrough\":1}", for:push))
        XCTAssertThrowsError(try decode("{\(header),\"acceptedThrough\":2}", for:push))
        for invalid in ["\"idle\":false", "\"idle\":true,\"seq\":1", "\"seq\":1,\"data\":\"AB==\"",
                        "\"seq\":2,\"data\":\"AA==\"", "\"seq\":1,\"data\":\"\"",
                        "\"seq\":1,\"data\":\"\((chunk + Data([0])).base64EncodedString())\""] {
            XCTAssertThrowsError(try decode("{\(header),\(invalid)}", for:pull))
        }
        for bad: V3Request in [
            .relayPush(callID:call,seq:0,data:chunk), .relayPush(callID:call,seq:1,data:chunk+Data([0])),
            .challenge(callID:call,spki:Data(spki.dropFirst())), .state(session:session, renew:true),
            .state(callID: call,session:session,recoveryID:recovery), .approvalRecord(callID:call,slot:0),
            .token(callID:call,requestID:call,participant:john),
            .approve(callID:call,challengeID:challenge,signature:Data(),optional:nil),
            .hangup(callID:"bad",action:.hangup)
        ] { XCTAssertThrowsError(try bad.body()) }
    }
}
#endif
