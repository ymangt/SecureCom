#if targetEnvironment(simulator)
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import SecureCom

/// Deliberately ignores task cancellation at a selected boundary. The test
/// releases the continuation only after inspecting synchronous local effects.
@MainActor
final class AttemptFixture: CallService, CallIdentity, PeerStorage {
    enum Point: String, CaseIterable {
        case directory, state, create, challenge, prepare, prompt, signing, approve, own, peer, verify
        case start, push, pull, wire, poll, close, hangup, watch, call, eof
    }

    let suite = "test.securecom.calls." + UUID().uuidString
    let defaults: UserDefaults
    let key: MLDSA65.PrivateKey
    var other: Data
    let publicKey: Data
    let installation = UUID().uuidString
    let account: Enrollment
    let descriptor1 = UUID().uuidString.lowercased()
    var descriptor2 = UUID().uuidString.lowercased()
    var id = UUID().uuidString.lowercased()
    var challenge = UUID().uuidString.lowercased()
    let issued = Int(Date.now.timeIntervalSince1970 * 1000) - 500
    var local = false, peer = true, ended = false, idle = false
    var roomClosurePending = false, participantRemovalPending = false
    var expiredInvitation = false
    var lostApproval = false, lostPush = false, lostPull = false, wrongReceipt = false
    var failEnd = false, failClose = false, rejectVerification = false
    var rejectRequest: V3Error?
    var rejectDirectory: V3Error?
    var rejectWatch: V3Error?
    var beforeDispatch: (() async -> Void)?
    var rejectApproval: V3Error?
    var conflictAfterAccept: Bool?
    var holdMonitoredPull = false
    var missing = false
    var monitoredPull: AsyncStream<Void>.Continuation?
    var pullFailures = [Error]()
    var pendingPulls = 0
    enum ChangedRecord: CaseIterable { case challenge, time, nonce, spki, signature }
    var replaced: ChangedRecord?
    var missingRecord = 0
    var invalidChallenge = false, refused = false, keyMissing = false, wrongLocal = false
    var omitAccept = false, badRelay = false, wrongOrigin = false
    var lease = 35_000, wait = 60_000
    var initiator = Person.mark
    var clockStart: ContinuousClock.Instant?
    var lastStart: ContinuousClock.Instant?
    var signature = Data(repeating: 2, count: 3309)
    private(set) var hits: [Point: Int] = [:]
    private(set) var pushes: [OrderedRelay.Chunk] = []
    private(set) var pulls = [UInt32]()
    private(set) var ends = [String]()
    private(set) var actions = [V3Request.End]()
    var owners = [TestHandshake]()
    let audio = InitialAudioFixture()
    var hold = Set<Point>()
    var waiting = [Point: CheckedContinuation<Void, Never>]()
    var veto: String?
    var items = [String: Data]()

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        key = try MLDSA65.PrivateKey()
        other = try MLDSA65.PrivateKey().publicKey.rawRepresentation
        publicKey = Data([48,130,7,178,48,11,6,9,96,134,72,1,101,3,4,3,18,3,130,7,161,0])
            + (try MLDSA65.PrivateKey()).publicKey.rawRepresentation
        account = Enrollment(person: .john, server: try XCTUnwrap(URL(string: CallDeployment.standard.approval)),
                             session: String(repeating: "b", count: 64), ecdsaEnrolled: false)
        try pair()
    }

    func model(clock: AudioLeaseClock? = nil) -> CallModel {
        if let clock { audio.now = clock.now }
        return CallModel(enrollment: account, defaults: defaults, leaseClock: clock, identity: self, service: self,
                  storage: self, microphone: audio, factory: { [weak self] _, _ in
            guard let self else { throw CancellationError() }
            return await self.make()
        })
    }

    func make() async -> TestHandshake {
        await suspend(.create)
        let value = TestHandshake(fixture: self)
        owners.append(value)
        return value
    }

    func pair() throws {
        let store = VerifiedPeerStore(profile: .standard, storage: self, invalidate: {})
        let identity = try XCTUnwrap(pairingIdentity())
        if !items.isEmpty { try store.mismatch() }
        guard case .compare(let comparison, _) = try store.review(identity: identity, directory: directory)
        else { return XCTFail("Missing comparison") }
        _ = try store.save(comparison, checked: Set(0..<16))
    }

    var directory: PeerDirectory {
        .init(approvalOrigin: CallDeployment.standard.approval,
              mediaOrigin: wrongOrigin ? "ws://127.0.0.1:9876" : CallDeployment.standard.media,
              entries: [.init(slot: 1, mlDsaPublicKey: key.publicKey.rawRepresentation),
                        .init(slot: 2, mlDsaPublicKey: other)])
    }

    func clean() {
        audio.clean()
        monitoredPull?.finish()
        hold.removeAll()
        for point in Array(waiting.keys) { release(point) }
        defaults.removePersistentDomain(forName: suite)
    }

    func suspend(_ point: Point) async {
        hits[point, default: 0] += 1
        guard hold.remove(point) != nil else { return }
        await withCheckedContinuation { continuation in
            XCTAssertNil(waiting[point])
            waiting[point] = continuation
        }
    }

    func release(_ point: Point) {
        waiting.removeValue(forKey: point)?.resume()
    }

    func read(_ item: PeerItem) -> Data? { items[item.rawValue] }
    func write(_ data: Data, to item: PeerItem) { items[item.rawValue] = data }
    func checkEligibility() {}
    func enrollment() -> Enrollment? { account }
    func save(_ enrollment: Enrollment) { XCTFail("Unexpected setup") }
    func registrationSession(server: URL, person: Person) throws -> String { throw IdentityError.invalidBinding }
    func mlDsaPublicKey() -> Data { key.publicKey.rawRepresentation }
    func ecdsaPublicKey() throws -> Data { throw IdentityError.keyUnavailable }
    func signingFingerprint() -> String? { nil }

    func pairingIdentity() throws -> PeerIdentity? {
        if keyMissing { throw IdentityError.keyUnavailable }
        return .init(installation: wrongLocal ? UUID().uuidString : installation,
                     person: .john, origin: account.server.absoluteString, publicKey: key.publicKey.rawRepresentation)
    }

    func sign(_ payload: String, includeECDSA: Bool, beforeSigning: @MainActor () async throws -> Void,
              record: (String, Duration) -> Void) async throws -> ApprovalSignatures {
        await suspend(.prompt)
        if refused { throw IdentityError.canceled }
        try await beforeSigning()
        let signature = try key.signature(for: Data(payload.utf8))
        await suspend(.signing)
        return .init(mlDsa: signature, ecdsa: nil)
    }

    @MainActor func wait(_ watch: V3Transport.Watch) async throws {
        switch watch {
        case .changes:
            await suspend(.watch)
            try Task.checkCancellation()
            if let rejectWatch { throw rejectWatch }
        case .presence(let id):
            try await audio.watch(id)
        }
    }

    private func view() -> [String: Any] {
        if idle { return ["ended": false, "roomAccess": false, "results": [String: String]()] }
        let slots: [Int] = (local ? [1] : []) + (peer ? [2] : [])
        var body: [String: Any] = [
            "callID": id, "initiator": initiator.rawValue, "ended": ended, "roomAccess": !ended && local && peer,
            "results": [
                "John": ["mlDsa": local ? "verified" : "pending", "ecdsa": "missing"],
                "Mark": ["mlDsa": peer ? "verified" : "pending", "ecdsa": "missing"]
            ]
        ]
        if ended {
            body["termination"] = expiredInvitation ? ["reason": "invitationExpired"] : ["reason": "canceled", "by": "John"]
            if roomClosurePending { body["roomClosurePending"] = true }
            if participantRemovalPending { body["participantRemovalPending"] = true }
        } else {
            body["descriptor"] = ["callID": id, "initiatorSlot": initiator == .john ? 1 : 2,
                                  "participant1": descriptor1, "participant2": descriptor2] as [String: Any]
            body["acceptedSlots"] = slots
            if slots.count == 2 && missing { body["missingAudio"] = ["Mark"] }
            if slots.count == 1 { body["approvalRemainingMs"] = wait }
            if slots.count == 2 { body["audioLeaseRemainingMs"] = lease }
        }
        return body
    }

    @MainActor func checkIn(_ route: V3Request, admit: @escaping @MainActor @Sendable () throws -> Void)
        async throws -> V3Transport.Observation {
        await beforeDispatch?()
        try admit()
        return try await send(route)
    }

    @MainActor func send(_ route: V3Request) async throws -> V3Transport.Observation {
        let started = clockStart ?? ContinuousClock.now
        func response(_ reply: V3Reply) -> V3Transport.Observation {
            .init(reply: reply, started: started, version: audio.version ?? descriptor1)
        }
        func reply(_ body: [String: Any]) throws -> V3Transport.Observation {
            let all = body.merging(["protocol": "sc3", "suite": "0002"]) { _, value in value }
            return response(try route.decode(JSONSerialization.data(withJSONObject: all), profile: .standard))
        }
        _ = try route.body()
        if let call = route.callID, call != id { throw V3Error.response(409) }
        switch route {
        case .directory:
            let snapshot = directory
            let rejected = rejectDirectory
            await suspend(.directory)
            if let rejected { throw rejected }
            return response(.directory(snapshot))
        case .state(_, let session, let renew, let recovery):
            XCTAssertNil(recovery)
            if let session {
                if renew { XCTAssertGreaterThanOrEqual(audio.decisions.count, 3) }
                let body = audio.view(view(), session: session, renew: renew)
                let result = try reply(body)
                try await audio.read(renew: renew)
                return result
            }
            XCTAssertFalse(renew)
            let rejected = rejectRequest
            let snapshot = try reply(view())
            lastStart = started
            await suspend(.state)
            if let rejected { throw rejected }
            return snapshot
        case .call:
            guard idle else { throw V3Error.invalid }
            idle = false
            initiator = .john
            let snapshot = try reply(view())
            await suspend(.call)
            return snapshot
        case .challenge(_, let bytes):
            XCTAssertEqual(bytes, publicKey)
            await suspend(.challenge)
            if invalidChallenge { throw V3Error.invalid }
            return try reply(["callID": id, "challengeID": challenge, "issuedAt": issued, "expires": issued + 60_000,
                              "nonce": String(repeating: "A", count: 43),
                              "payload": "SecureCom approval v3\n" + String(repeating: "A", count: 202)])
        case .approve(_, let challengeID, let submitted, _):
            XCTAssertEqual(challengeID, challenge)
            if let rejectApproval { throw rejectApproval }
            signature = submitted
            local = true
            let approval = try reply(view())
            await suspend(.approve)
            if lostApproval { throw URLError(.networkConnectionLost) }
            return approval
        case .approvalRecord(_, let slot):
            await suspend(slot == 1 ? .own : .peer)
            if missingRecord > 0 { missingRecord -= 1; throw V3Error.response(409) }
            let signed = wrongReceipt || replaced == .signature ? Data(repeating: 1, count: 3309) : signature
            let spki = replaced == .spki ? Data(publicKey.prefix(22)) + other : publicKey
            let nonce = replaced == .nonce ? String(Data(repeating: 1, count: 32).base64EncodedString().dropLast()) : String(repeating: "A", count: 43)
            let issue = issued + (replaced == .time ? 1 : 0)
            return try reply([
                "callID": id, "slot": slot, "challengeID": slot == 1 && replaced != .challenge ? challenge : UUID().uuidString.lowercased(),
                "issuedAt": issue, "expires": issue + 60_000, "acceptedAt": issued + 200,
                "nonce": nonce, "spki": spki.base64EncodedString(),
                "mlDsaSignature": signed.base64EncodedString()
            ])
        case .relayPush(_, let sequence, let bytes):
            pushes.append(.init(sequence: sequence, bytes: bytes))
            if bytes == Data([5]) { await audio.wait(.receiptAck) }
            await suspend(.push)
            if lostPush { lostPush = false; throw URLError(.timedOut) }
            return response(.acceptedThrough(sequence))
        case .relayPull(_, let after):
            pulls.append(after)
            await suspend(.pull)
            if lostPull { lostPull = false; throw URLError(.networkConnectionLost) }
            if pendingPulls > 0 { pendingPulls -= 1; throw V3Error.relayPullPending }
            if after == 1, let conflictAfterAccept {
                ended = conflictAfterAccept
                throw V3Error.response(409)
            }
            if after == 1, holdMonitoredPull {
                let pair = AsyncStream<Void>.makeStream()
                monitoredPull = pair.continuation
                defer { monitoredPull = nil }
                for await _ in pair.stream {}
                try Task.checkCancellation()
                if !pullFailures.isEmpty { throw pullFailures.removeFirst() }
                return response(.idle)
            }
            if after == 0 && !omitAccept { return response(.chunk(badRelay ? 2 : 1, Data([3]))) }
            if after == 0 && hits[.poll] == nil { return response(.idle) }
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        case .hangup(let callID, let action):
            actions.append(action)
            ends.append(callID)
            let old = ended
            ended = true
            let terminal = try reply(view())
            ended = old
            await suspend(.hangup)
            if failEnd { throw URLError(.notConnectedToInternet) }
            if id == callID { ended = true }
            return terminal
        case .token(let call, let request, let participant):
            XCTAssertEqual(participant, descriptor1)
            return try reply(await audio.token(call: call, request: request, participant: participant))
        }
    }
}

@MainActor
final class TestHandshake: HandshakeOwner {
    unowned let fixture: AttemptFixture
    nonisolated let publicKey: Data
    private nonisolated let revoked = Mutex(false)
    nonisolated var isRevoked: Bool { revoked.withLock { $0 } }
    private var advancing = false
    init(fixture: AttemptFixture) {
        self.fixture = fixture
        publicKey = fixture.publicKey
    }

    @MainActor func prepare(_ challenge: V3Challenge, now: UInt64) async throws -> ApprovalAuthorization.Prepared {
        await fixture.suspend(.prepare)
        return .init(callID: challenge.callID, publicKey: publicKey, payload: challenge.payload)
    }

    @MainActor func verify(_ records: [V3Record], submitted: Data, deadline: ContinuousClock.Instant) async throws {
        XCTAssertEqual(records.map(\.slot), [1, 2])
        XCTAssertEqual(submitted.count, 224 + 3309 + 1974 + 6)
        XCTAssertGreaterThan(deadline, .now)
        await fixture.suspend(.verify)
        if fixture.rejectVerification { throw V3Error.invalid }
    }

    @MainActor func advance(_ event: HandshakeEvent) async throws -> HandshakeStep {
        XCTAssertFalse(advancing)
        XCTAssertFalse(isRevoked)
        advancing = true
        defer { advancing = false }
        switch event {
        case .start:
            await fixture.suspend(.start)
            return .init(stage: .negotiating, outbound: [Data([1]), Data([2])])
        case .wire(let data):
            XCTAssertEqual(data, Data([3]))
            await fixture.suspend(.wire)
            return .init(stage: .accepted, outbound: [Data([4])])
        case .begin, .activate, .release, .renew:
            return try await fixture.audio.advance(event)
        case .poll:
            if fixture.audio.began { return try await fixture.audio.advance(event) }
            await fixture.suspend(.poll)
            return .init(stage: .confirming, outbound: [])
        case .endOfStream:
            await fixture.suspend(.eof)
            return .init(stage: .ended, outbound: [])
        }
    }

    nonisolated func revoke() { revoked.withLock { $0 = true } }

    nonisolated func shortenLease(to deadline: ContinuousClock.Instant) { limits.withLock { $0.append(deadline) } }
    private let limits = Mutex<[ContinuousClock.Instant]>([])
    nonisolated var shortened: [ContinuousClock.Instant] { limits.withLock { $0 } }
    func retirement() async -> AudioRetirement? { nil }

    @MainActor func close() async -> Bool {
        XCTAssertTrue(isRevoked)
        await fixture.suspend(.close)
        return !fixture.failClose
    }
}
#endif
