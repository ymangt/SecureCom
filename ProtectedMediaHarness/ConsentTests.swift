#if !targetEnvironment(simulator)
#error("Synthetic consent checks must run on the simulator")
#endif
import CryptoKit
import Foundation
import SecureMedia

// Compile the fixture signer once per historical profile. The packaged
// consumer module is unchanged in both runs and has no testable import.
@main private enum ConsentTests {
    typealias V = ApprovalV3
    enum Failure: Error { case accepted, invalid, lifecycle }

    static func id() -> String { UUID().uuidString.lowercased() }

    struct Input {
        var call: V.Call
        var slot: UInt8
        var local, compared, submission: Data
        var records: [Data]
        var accepted: [UInt8] = [1,2]
        var remaining: UInt64 = 33_000
        var wait: UInt64 = 48_000
        var observed = ContinuousClock.now

        var expectedApproval = "http://127.0.0.1:38554"
        var expectedMedia = "ws://127.0.0.1:38555"

        func descriptor() throws -> CallDescriptor {
            try CallDescriptor(expectedApproval:expectedApproval, expectedMedia:expectedMedia,
                               approvalOrigin:call.approvalOrigin,mediaOrigin:call.mediaOrigin,
                               id:call.id,initiator:call.initiator,participants:call.participants,
                               devices:call.devices,ownSlot:slot,ownKey:local,compared:compared)
        }
        func consent() throws -> CallConsent {
            try CallConsent(descriptor:descriptor(),acceptedSlots:accepted,records:records,submitted:submission,
                            now:1_800_000_000_000,waitRemaining:wait,leaseRemaining:remaining,
                            observedAt:observed)
        }
        func rejects(_ change: (inout Input) -> Void) throws {
            var changed=self
            change(&changed)
            do { _ = try changed.consent() } catch { return }
            throw Failure.accepted
        }
    }

    static func run(_ initiator: UInt8, _ first: UInt8) async throws -> Int {
        let owners = try [ProtectedAudioCall(),ProtectedAudioCall()]
        let keys = try [MLDSA65.PrivateKey(),MLDSA65.PrivateKey()]
        let call = V.Call(approvalOrigin:"http://127.0.0.1:38554",mediaOrigin:"ws://127.0.0.1:38555",
                          id:id(),initiator:initiator,participants:[id(),id()],
                          devices:keys.map { $0.publicKey.rawRepresentation })
        let domain = try V.field(call.approvalOrigin) + V.field(call.mediaOrigin)
        var pair = try V.field("SecureCom pair v1") + V.field(domain)
        var records = [Data](), submitted = [Data]()
        let now: UInt64 = 1_800_000_000_000
        for i in 0...1 {
            let slot = UInt8(i+1)
            pair.append(slot)
            pair += try V.field(call.devices[i])
            let c = V.Consent(slot:slot,challenge:id(),issued:now-5000,expiry:now+55_000,
                              nonce:Data((0..<32).map { _ in UInt8.random(in:.min ... .max) }),
                              spki:owners[i].publicKey)
            let signature = try keys[i].signature(for:V.message(call,c))
            let seen = now - (slot==first ? 500:0)
            let wire: [String:Any] = [
                "protocol":"sc3", "suite":V.wireSuite, "callID":call.id, "slot":Int(slot),
                "challengeID":c.challenge, "issuedAt":c.issued, "expires":c.expiry,
                "nonce":V.base64URL(c.nonce), "spki":c.spki.base64EncodedString(),
                "mlDsaSignature":signature.base64EncodedString(), "acceptedAt":seen
            ]
            records.append(try JSONSerialization.data(withJSONObject:wire, options:[.sortedKeys]))
            submitted.append(try V.envelope(call,V.Record(consent:c,signature:signature,accepted:seen)))
        }
        let parsed = try records.enumerated().map { i,body in
            try V.record(body,for:call,expectedSlot:UInt8(i+1))
        }
        var checks = 0
        for i in 0...1 {
            let slot = UInt8(i+1)
            let good = Input(call:call,slot:slot,local:call.devices[i],compared:V.hash(pair),
                             submission:submitted[i],records:records)
            // The positive control independently verifies this fixture under
            // the profile that actually signed it before testing the product.
            try V.checkPair(call,compared:good.compared,ownSlot:slot,ownKey:good.local)
            _ = try V.verify(call,parsed,ownSlot:slot,submitted:submitted[i],now:now,
                             waitRemaining:good.wait,leaseRemaining:good.remaining)
            #if SC_M1_FIXTURE
            try good.rejects { _ in }
            let relabeled = records.map {
                Data(String(decoding:$0,as:UTF8.self)
                    .replacingOccurrences(of:#""suite":"0001""#,with:#""suite":"0002""#).utf8)
            }
            guard zip(records,relabeled).allSatisfy({ $0 != $1 }) else { throw Failure.invalid }
            try good.rejects { $0.records = relabeled }
            checks += 2
            #else
            let consent = try good.consent()
            let challenge = parsed[i].consent
            let bytes = try V.message(call,challenge)
            let approval = try await owners[i].approval(
                for:good.descriptor(), challengeID:challenge.challenge, issuedAt:challenge.issued,
                expires:challenge.expiry, nonce:challenge.nonce, payload:String(decoding:bytes,as:UTF8.self), now:now)
            guard approval.utf8.elementsEqual(bytes) else { throw Failure.invalid }
            let changes: [(inout Input) -> Void] = [
                { $0.accepted=[2,1] }, { $0.accepted=[1] }, { $0.accepted=[1,1] },
                { $0.records.reverse() }, { $0.records.removeLast() },
                { $0.slot=0 }, { $0.slot=3 }, { $0.local=call.devices[1-i] },
                { $0.compared[0] ^= 1 }, { $0.submission[0] ^= 1 },
                { $0.call.id=id() }, { $0.call.initiator=3-initiator },
                { $0.call.devices.reverse() }, { $0.call.participants.reverse() },
                { $0.call.mediaOrigin="ws://127.0.0.1:38556" },
                { $0.call.approvalOrigin="https://other.invalid" },
                { $0.expectedApproval="http://127.0.0.1:38553" }, { $0.expectedMedia="ws://127.0.0.1:38556" },
                { $0.expectedApproval="https://approval.invalid" }, { $0.expectedMedia="wss://127.0.0.1:38555" },
                { $0.expectedApproval="http://localhost:38554" }, { $0.expectedMedia="ws://localhost:38555" },
                { $0.expectedApproval="http://127.0.0.1" }, { $0.expectedMedia="ws://127.0.0.1" },
                { $0.observed = .now.advanced(by:.seconds(10)) },
                { $0.observed = .now.advanced(by:.seconds(-35)) },
                { $0.remaining=0 }, { $0.remaining=35001 }, { $0.wait=0 }, { $0.wait=60001 },
                { $0.records[1-i]=Data([0xff]) },
                { $0.records[i].insert(contentsOf:#""suite":"0002","#.utf8,at:1) },
                { $0.records[1-i].append(Data(repeating:32,count:16384)) }
            ]
            for change in changes { try good.rejects(change) }
            let other = try ProtectedAudioCall()
            let wrong = try? await other.advance(.start(consent))
            guard wrong == nil, await other.close() else { throw Failure.lifecycle }
            let start = try await owners[i].advance(.start(consent))
            guard start.phase == .handshake, start.generation == 0,
                  !start.inputAdmitted, !start.playoutAdmitted, start.sealed == 0,
                  start.wire.isEmpty == (slot != initiator) else { throw Failure.invalid }
            let duplicate = try? await owners[i].advance(.start(consent))
            guard duplicate == nil else { throw Failure.accepted }
            checks += changes.count + 3
            #endif
            guard await owners[i].close(), await owners[i].close() else { throw Failure.lifecycle }
        }
        return checks
    }
    static func main() async {
        do {
            var checks=0
            for initiator in UInt8(1)...2 {
                for first in UInt8(1)...2 { checks += try await run(initiator,first) }
            }
            print("Packaged consent checks with signed suite \(V.wireSuite) passed \(checks)")
        } catch {
            print("Packaged consent checks failed")
            exit(1)
        }
    }
}
