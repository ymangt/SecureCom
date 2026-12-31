import CryptoKit
import Darwin
import Foundation
import XCTest

struct TestCall {
    typealias V3 = ApprovalV3
    let a: PeerHarness
    let b: PeerHarness
    var call: V3.Call
    var records: [V3.Record]
    let keys: [MLDSA65.PrivateKey]
    let submitted: [Data]
    let now: UInt64 = 1_800_000_000_000

    init(initiator: UInt8 = 1, first: UInt8 = 2, clock: @escaping () -> ContinuousClock.Instant = { .now }) throws {
        a = try PeerHarness(now: clock)
        b = try PeerHarness(now: clock)
        keys = try [MLDSA65.PrivateKey(), MLDSA65.PrivateKey()]
        let descriptor = V3.Call(approvalOrigin: "https://approval.invalid", mediaOrigin: "wss://media.invalid",
                                 id: UUID().uuidString.lowercased(), initiator: initiator,
                                 participants: [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()],
                                 devices: keys.map { $0.publicKey.rawRepresentation })
        call = descriptor
        records = []
        for i in 0...1 {
            let issue = now - 5000
            let c = V3.Consent(slot: UInt8(i + 1), challenge: UUID().uuidString.lowercased(),
                               issued: issue, expiry: issue + 60_000,
                               nonce: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }),
                               spki: i == 0 ? a.spki : b.spki)
            let sig = try keys[i].signature(for: V3.message(descriptor, c))
            records.append(V3.Record(consent: c, signature: sig, accepted: now - (c.slot == first ? 500 : 0)))
        }
        submitted = try records.map { try V3.envelope(descriptor, $0) }
    }

    func binding(_ slot: UInt8, alternative: [V3.Record]? = nil) throws -> V3.Verified {
        try V3.verify(call, alternative ?? records, ownSlot: slot, submitted: submitted[Int(slot-1)],
                      now: now, waitRemaining: 55_000, leaseRemaining: 34_000)
    }

    func start(_ clientFixture: SCFixture = SC_NORMAL, _ serverFixture: SCFixture = SC_NORMAL) throws {
        try a.start(binding(1), fixture: call.initiator == 1 ? clientFixture : serverFixture)
        try b.start(binding(2), fixture: call.initiator == 2 ? clientFixture : serverFixture)
    }

    @discardableResult
    func transfer(_ from: PeerHarness, _ to: PeerHarness, limit: Int = 8192) throws -> Int {
        var count = 0
        while count <= 65_536 {
            let chunk = try from.drain(limit: limit)
            if chunk.isEmpty { return count }
            try to.receive(chunk)
            count += chunk.count
            if to.stage == .connecting { try to.step() }
        }
        throw PeerHarness.Failure.transport
    }

    @discardableResult
    func handshake(limit: Int = 8192) throws -> Int {
        try a.step()
        try b.step()
        var total = 0
        for _ in 0..<8 {
            let count = try transfer(a,b,limit: limit) + transfer(b,a,limit: limit)
            total += count
            if a.stage == .verified && b.stage == .verified { return total }
            if count == 0 { break }
        }
        throw PeerHarness.Failure.transport
    }

    func confirm() throws {
        try a.confirm()
        try b.confirm()
        for _ in 0..<2 {
            try transfer(a,b,limit: 7)
            try transfer(b,a,limit: 13)
            try a.process()
            try b.process()
        }
        guard a.stage == .accepted && b.stage == .accepted else { throw PeerHarness.Failure.acceptance }
    }
    func match() throws {
        try a.startGeneration()
        try b.startGeneration()
        let (client, server) = call.initiator == 1 ? (a, b) : (b, a)
        try transfer(client,server)
        try server.process()
        try transfer(server,client)
        try client.process()
    }
}

// Model duplicate completions for a single attempt. Only the verdict can cross
// the actor boundary. Peer owners and C handles never leave it.
private actor Attempt {
    enum Verdict: Sendable { case finished, consumed, cancelled }
    private var call: TestCall?
    private weak var first: PeerHarness?
    private weak var second: PeerHarness?

    init() throws {
        let fixture = try TestCall()
        try fixture.start()
        try fixture.handshake()
        first = fixture.a
        second = fixture.b
        call = fixture
    }

    func finish() throws -> Verdict {
        guard let active = call else { return .consumed }
        call = nil
        defer { active.a.close(); active.b.close() }
        guard !Task.isCancelled else { return .cancelled }
        try active.confirm()
        try active.match()
        guard !Task.isCancelled else { return .cancelled }
        try active.a.checkAgreement(with: active.b)
        return .finished
    }

    var released: Bool { call == nil && first == nil && second == nil }
}

final class PeerHandshakeTests: XCTestCase {
    func testCompetingCompletionsAndCancellation() async throws {
        let owner = try Attempt()
        let results = try await withThrowingTaskGroup(of: Attempt.Verdict.self) { group in
            for _ in 0..<32 { group.addTask { try await owner.finish() } }
            var verdicts = [Attempt.Verdict]()
            for try await result in group { verdicts.append(result) }
            return verdicts
        }
        XCTAssertEqual(results.filter { $0 == .finished }.count, 1)
        XCTAssertEqual(results.filter { $0 == .consumed }.count, 31)
        let released = await owner.released
        XCTAssertTrue(released)

        let cancelled = try Attempt()
        let (waiting, signal) = AsyncStream<Void>.makeStream()
        let verdict = try await withThrowingTaskGroup(of: Attempt.Verdict.self) { group in
            group.addTask {
                for await _ in waiting { break }
                return try await cancelled.finish()
            }
            group.cancelAll()
            signal.finish()
            return try await group.next()
        }
        XCTAssertEqual(verdict, .cancelled)
        let late = try await cancelled.finish()
        XCTAssertEqual(late, .consumed)
        let discarded = await cancelled.released
        XCTAssertTrue(discarded)
    }

    func testDistinctFullHandshakesAndLocalCosts() throws {
        func clock() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func summary(_ samples: [UInt64]) -> String {
            let values = samples.sorted()
            return [50, 95].map { String(values[($0 * values.count + 99)/100 - 1] / 1000) }.joined(separator: "/")
        }
        var rss = rusage()
        var setup = [UInt64](), handshakes = [UInt64](), controls = [UInt64]()
        var sizes = [Int]()
        let reference = try TestCall()
        defer { reference.a.close(); reference.b.close() }
        try reference.start()
        try reference.handshake()
        try reference.confirm()
        try reference.match()
        for i in 0..<30 {
            let start = clock()
            let f = try TestCall(initiator: i.isMultiple(of: 2) ? 1 : 2)
            try f.start()
            let configured = clock()
            sizes.append(try f.handshake())
            let authenticated = clock()
            try f.confirm()
            try f.match()
            let matched = clock()
            XCTAssertTrue(try f.a.distinctFrom(reference.a))
            try f.a.checkAgreement(with: f.b)
            setup.append(configured - start)
            handshakes.append(authenticated - configured)
            controls.append(matched - authenticated)
        }
        try reference.a.checkAgreement(with: reference.b)
        XCTAssertTrue(sizes.allSatisfy { $0 > 12_902 })
        XCTAssertEqual(getrusage(RUSAGE_SELF, &rss), 0)
        print("SC metrics n=30 us p50/p95 fixture=\(summary(setup)) handshake=\(summary(handshakes)) " +
              "controls=\(summary(controls)) TLS bytes=\(sizes.min() ?? 0)...\(sizes.max() ?? 0) " +
              "runner peak RSS bytes=\(rss.ru_maxrss)")
    }

    func testMutualRawKeysInBothRolesAndFragmentation() throws {
        for (initiator, limit): (UInt8, Int) in [(1, 8192), (2, 97), (1, 1)] {
            let f = try TestCall(initiator: initiator)
            try f.start()
            let bytes = try f.handshake(limit: limit)
            XCTAssertGreaterThan(bytes, 12_902)
            try f.confirm()
            try f.match()
            try f.a.checkAgreement(with: f.b)
            XCTAssertEqual(f.a.stage, .closed)
            XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
        }
    }

    func testUnsupportedNegotiationAndMissingCredentials() throws {
        for initiator in UInt8(1)...2 {
            for fixture in [SC_NO_KEY, SC_OTHER_GROUP, SC_OTHER_SIGNATURE, SC_OTHER_ALPN,
                            SC_NO_VERIFIER, SC_X509, SC_OTHER_CIPHER, SC_TLS12] {
                let f = try TestCall(initiator: initiator)
                try f.start(fixture)
                XCTAssertThrowsError(try f.handshake(), "fixture \(fixture.rawValue)") { error in
                    XCTAssertEqual(error as? PeerHarness.Failure, .tls)
                }
                XCTAssertTrue(f.a.stage == .closed || f.b.stage == .closed)
                XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
            }
            for fixture in [SC_NO_VERIFIER, SC_NO_KEY, SC_X509] {
                let f = try TestCall(initiator: initiator)
                try f.start(SC_NORMAL, fixture)
                XCTAssertThrowsError(try f.handshake()) { XCTAssertEqual($0 as? PeerHarness.Failure, .tls) }
                XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
            }
        }
    }

    func testWrongPinInEitherDirection() throws {
        for changed in 0...1 {
            let f = try TestCall()
            var altered = f.records
            altered[changed].consent.spki = try PeerHarness().spki
            let message = try ApprovalV3.message(f.call, altered[changed].consent)
            altered[changed].signature = try f.keys[changed].signature(for: message)
            try f.a.start(f.binding(1, alternative: changed == 1 ? altered : nil))
            try f.b.start(f.binding(2, alternative: changed == 0 ? altered : nil))
            XCTAssertThrowsError(try f.handshake())
            XCTAssertEqual(changed == 1 ? f.a.stage : f.b.stage, .closed)
            XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
        }
    }

    func testClientFinishedDoesNotEstablishAcceptance() throws {
        let f = try TestCall()
        try f.start()
        try f.a.step()
        try f.transfer(f.a, f.b)
        try f.transfer(f.b, f.a)
        XCTAssertEqual(f.a.stage, .verified)
        XCTAssertEqual(f.b.stage, .connecting)
        try f.a.confirm()
        XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
    }

    func testWithheldAcceptBlocksAgreement() throws {
        let f = try TestCall()
        try f.start()
        try f.handshake()
        try f.a.confirm()
        try f.b.confirm()
        try f.transfer(f.a, f.b)
        try f.transfer(f.b, f.a)
        try f.a.process()
        try f.b.process()
        try f.transfer(f.a, f.b)
        try f.b.process()
        XCTAssertEqual(f.b.stage, .accepted)
        XCTAssertEqual(f.a.stage, .accepting)
        XCTAssertThrowsError(try f.a.startGeneration())
        XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
    }

    func testConflictingValidReceiptsFailBeforeAccept() throws {
        let f = try TestCall()
        var other = f.records
        other[1].consent.nonce[0] ^= 1
        other[1].signature = try f.keys[1].signature(for: ApprovalV3.message(f.call, other[1].consent))
        try f.a.start(f.binding(1, alternative: other))
        try f.b.start(f.binding(2))
        try f.handshake()
        XCTAssertThrowsError(try f.confirm()) { XCTAssertEqual($0 as? PeerHarness.Failure, .acceptance) }
        XCTAssertThrowsError(try f.a.checkAgreement(with: f.b))
    }

    func testChangedStreamAndPreviousCallReplay() throws {
        for replay in [false, true] {
            let f = try TestCall()
            try f.start()
            try f.handshake()
            try f.a.confirm()
            try f.b.confirm()
            var wire = try f.a.drain()
            if replay {
                let previous = try TestCall()
                try previous.start()
                try previous.handshake()
                try previous.a.confirm()
                wire = try previous.a.drain()
            } else {
                wire[wire.count-1] ^= 1
            }
            try f.b.receive(wire)
            XCTAssertThrowsError(try f.b.process()) { XCTAssertEqual($0 as? PeerHarness.Failure, .tls) }
            XCTAssertEqual(f.b.stage, .closed)
        }
    }

    func testBoundedOneShotOwners() throws {
        let f = try TestCall()
        let other = try TestCall()
        XCTAssertThrowsError(try other.a.start(f.binding(1)))
        try f.start()
        XCTAssertThrowsError(try f.a.start(f.binding(1)))
        XCTAssertThrowsError(try f.b.receive(Data(repeating: 1, count: 8193)))
        XCTAssertThrowsError(try f.b.step())
    }
}
