import Foundation
import XCTest
@testable import SecureCom

#if targetEnvironment(simulator)
@MainActor
final class PeerVerificationTests: XCTestCase {
    func testBothRolesAllProfilesMatchIndependentPairingVectors() async throws {
        // Node's independent length-prefixed encoder, public test bytes 0x11 / 0x22.
        let standard = "AD67 14C1 1AAE 5614 FC23 D8C6 3B6D 5AF2 665C 599E 66DE 28C9 73D4 065B 1B40 ABA9"
        let other = "4E91 E249 E48C BFAE 8C40 B542 9328 2FB1 8D97 1F4E BFF4 9DB1 9FDA 41C4 EC16 C823"
        let test = try XCTUnwrap(CallDeployment(approvalPort: 49120, mediaPort: 49220))
        for profile in [CallDeployment.standard, .iphone17, test] {
            for person in Person.allCases {
                let fixture = PeerFixture(profile, person)
                let review = fixture.review()
                await review.start()
                XCTAssertEqual(review.phase, .comparing)
                XCTAssertEqual(review.groups.joined(separator: " "), profile == test ? other : standard)
                XCTAssertEqual(review.groups.count, 16)
                XCTAssertEqual(fixture.memory.writes, 0)
                await review.confirm()
                XCTAssertFalse(review.canConfirm)
                for i in 0..<15 { review.toggle(i) }
                review.toggle(16)
                review.toggle(-1)
                await review.confirm()
                XCTAssertEqual(fixture.memory.writes, 0)
                review.toggle(15)
                XCTAssertTrue(review.canConfirm)
                review.toggle(0)
                XCTAssertFalse(review.canConfirm)
                review.toggle(0)
                await review.confirm()
                XCTAssertEqual(review.phase, .verified)
                XCTAssertTrue(review.groups.isEmpty)
                let restored = fixture.review()
                await restored.start()
                XCTAssertEqual(restored.phase, .verified)
                let verified = try XCTUnwrap(restored.verified)
                XCTAssertEqual(verified.devices, fixture.directory.entries.map(\.mlDsaPublicKey))
                XCTAssertTrue(verified.identity == fixture.identity)
            }
        }
    }

    func testInterruptedOrDamagedSaveNeverGrantsTrustAfterRestart() async throws {
        for fault in [MemoryPeers.Fault.firstWrite, .beforeRecord, .afterRecord, .badReadback, .commit, .lastRead] {
            let f = PeerFixture()
            let review = f.review()
            await review.start()
            f.memory.fault = fault
            await compare(review)
            XCTAssertNil(review.verified, "\(fault)")
            f.memory.fault = nil
            let restored = f.review()
            await restored.start()
            XCTAssertNotEqual(restored.phase, .verified, "\(fault)")
            XCTAssertNil(restored.verified)
            await compare(restored)
            XCTAssertEqual(restored.phase, .verified)
        }
    }

    func testMismatchPersistsAcrossDirectoryAndRecordRollbackAndNeedsFreshComparison() async throws {
        for profile in [CallDeployment.standard, .iphone17] {
            let f = PeerFixture(profile)
            let first = f.review()
            await first.start()
            await compare(first)
            let oldRecord = try XCTUnwrap(f.memory.items[.record])
            let original = f.directory
            f.replacePeer()
            let changed = f.review()
            await changed.start()
            XCTAssertTrue(changed.warning)
            XCTAssertNil(changed.verified)
            XCTAssertGreaterThan(f.invalidations, 0)
            changed.cancel()
            f.directory = original
            let rollback = f.review()
            await rollback.start()
            XCTAssertTrue(rollback.warning)
            XCTAssertNil(rollback.verified)
            rollback.different()
            XCTAssertTrue(rollback.groups.isEmpty)
            f.replacePeer()
            let replacement = f.review()
            await replacement.start()
            XCTAssertTrue(replacement.warning)
            await compare(replacement)
            XCTAssertEqual(replacement.phase, .verified)
            f.memory.items[.record] = oldRecord
            f.directory = original
            let stale = f.review()
            await stale.start()
            XCTAssertTrue(stale.warning)
            XCTAssertNil(stale.verified)
        }
    }

    func testRecheckingSameKeysAfterWarningDoesNotRestoreAnEarlierApprovalAttempt() async throws {
        let f = PeerFixture()
        let review = f.review()
        await review.start()
        await compare(review)
        let reserved = try XCTUnwrap(review.verified)
        let restored = f.review()
        await restored.start()
        XCTAssertTrue(restored.verified == reserved)

        f.replacePeer()
        await restored.start()
        XCTAssertTrue(restored.warning)
        XCTAssertNil(restored.verified)
        f.replacePeer() // Directory returned to the original keys.
        await restored.start()
        XCTAssertTrue(restored.warning)
        await compare(restored)
        let current = try XCTUnwrap(restored.verified)
        XCTAssertTrue(current.compared == reserved.compared)
        XCTAssertTrue(current.devices == reserved.devices)
        XCTAssertFalse(current == reserved, "An old approval must stay invalid after a new comparison")
        let reopened = f.review()
        await reopened.start()
        XCTAssertTrue(reopened.verified == current)
    }

    func testSelfRoleProfileAndDirectoryRefusals() async throws {
        for change: (PeerFixture) -> Void in [
            { $0.directory.entries.reverse() },
            { $0.directory.entries[1].slot = 1 },
            { $0.directory.entries.append($0.directory.entries[0]) },
            { $0.directory.entries[0].mlDsaPublicKey[0] ^= 1 },
            { $0.directory.entries[1].mlDsaPublicKey = $0.identity.publicKey },
            { $0.directory.entries[1].mlDsaPublicKey.removeLast() },
            { $0.directory.approvalOrigin = "http://127.0.0.1:8788" },
            { $0.directory.mediaOrigin = "ws://127.0.0.1:7881" },
            { $0.identity = PeerFixture(.standard, .mark).identity },
            { $0.directory.entries.swapAt(0,1) }
        ] {
            let f = PeerFixture()
            let ok = f.review()
            await ok.start()
            await compare(ok)
            change(f)
            let invalid = f.review()
            await invalid.start()
            XCTAssertNotEqual(invalid.phase, .verified)
            XCTAssertTrue(invalid.warning)
            XCTAssertNil(invalid.verified)
        }
    }

    func testMissingPeerLockedStorageCancelAndStaleRefresh() async throws {
        let f = PeerFixture()
        let directory = f.directory
        f.directory.entries.removeLast()
        let review = f.review()
        await review.start()
        XCTAssertEqual(review.phase, .waiting)
        f.directory = directory
        await review.start()
        review.toggle(0)
        review.cancel()
        XCTAssertEqual(review.phase, .canceled)
        XCTAssertTrue(review.groups.isEmpty)
        f.idle = false
        await review.start()
        XCTAssertEqual(review.phase, .busy)
        f.idle = true
        await review.start()
        f.onRead = { f.idle = false }
        await compare(review)
        XCTAssertNil(review.verified)
        XCTAssertEqual(f.memory.writes, 0)
        f.idle = true
        f.onRead = nil
        await review.start()
        f.replacePeer()
        await compare(review)
        XCTAssertNil(review.verified)
        XCTAssertTrue(review.warning)
        f.memory.locked = true
        let locked = f.review()
        await locked.start()
        XCTAssertEqual(locked.phase, .locked)
        f.memory.locked = false
        f.identityFailure = .keyUnavailable
        await locked.start()
        XCTAssertEqual(locked.phase, .missingKey)
        f.identityFailure = .storage
        await locked.start()
        XCTAssertEqual(locked.phase, .locked)
    }

    func testCancelDuringConfirmationRejectsLateResponseAndSecondTap() async throws {
        let f = PeerFixture()
        let review = f.review()
        await review.start()
        for i in 0..<16 { review.toggle(i) }
        let request = expectation(description: "request received")
        var pending: CheckedContinuation<Void, Never>?
        f.delay = {
            await withCheckedContinuation { next in pending = next; request.fulfill() }
        }
        let first = Task { await review.confirm() }
        await fulfillment(of: [request], timeout: 3)
        await review.confirm()
        review.cancel()
        f.delay = nil
        await review.start()
        try XCTUnwrap(pending).resume()
        await first.value
        XCTAssertEqual(review.phase, .comparing)
        XCTAssertTrue(review.checked.isEmpty)
        XCTAssertNil(review.verified)
        XCTAssertEqual(f.memory.writes, 0)
    }

    func testDifferentNumbersInAnotherWindowDiscardsStaleComparison() async throws {
        let f = PeerFixture()
        let a = f.review(), b = f.review()
        await a.start()
        await b.start()
        for i in 0..<16 { a.toggle(i) }
        b.different()
        await a.confirm()
        XCTAssertNil(a.verified)
        XCTAssertTrue(a.warning)
        XCTAssertTrue(a.checked.isEmpty)
        await b.start()
        for i in 0..<16 { a.toggle(i) }
        b.different()
        await a.confirm()
        XCTAssertNil(a.verified)
        XCTAssertTrue(a.warning)
        await compare(a)
        XCTAssertEqual(a.phase, .verified)
    }

    func testMalformedDirectoryBeforeComparisonLatchesButTemporaryFailureDoesNot() async throws {
        for error in [V3Error.invalid, .encoding, .destination, .size] {
            let f = PeerFixture()
            let first = f.review()
            await first.start()
            await compare(first)
            XCTAssertEqual(first.phase, .verified)
            f.directoryFailure = .response(503)
            await first.start()
            XCTAssertEqual(first.phase, .unavailable)
            XCTAssertNil(first.verified)
            XCTAssertFalse(first.warning)
            f.directoryFailure = nil
            await first.start()
            XCTAssertEqual(first.phase, .verified)
            f.directoryFailure = error
            await first.start()
            XCTAssertEqual(first.phase, .mismatch)
            XCTAssertTrue(first.warning)
            XCTAssertNil(first.verified)
            XCTAssertGreaterThan(f.invalidations, 0)
            f.directoryFailure = nil
            let restored = f.review()
            await restored.start()
            XCTAssertTrue(restored.warning)
            XCTAssertNil(restored.verified)
            await compare(restored)
            XCTAssertEqual(restored.phase, .verified)
        }
    }

    func testLockedRefusalStillInvalidatesAComparisonAlreadyCarryingAWarning() async {
        let f = PeerFixture()
        let a = f.review(), b = f.review()
        await a.start()
        a.different()
        await a.start()
        await b.start()
        XCTAssertTrue(a.warning)
        for i in 0..<16 { a.toggle(i) }
        f.memory.locked = true
        b.different()
        XCTAssertEqual(b.phase, .locked)
        f.memory.locked = false
        await a.confirm()
        XCTAssertNil(a.verified)
        XCTAssertTrue(a.warning)
        XCTAssertTrue(a.checked.isEmpty)
        await compare(a)
        XCTAssertEqual(a.phase, .verified)
    }

    func testWrongLocalProfileOrMissingLocalKeyStopsBeforeDirectory() async {
        let f = PeerFixture()
        let local = f.identity
        f.identity = PeerIdentity(installation: local.installation, person: local.person,
                                  origin: "http://127.0.0.1:8999", publicKey: local.publicKey)
        var fetched = false
        f.onRead = { fetched = true }
        let check = f.review()
        await check.start()
        XCTAssertFalse(fetched)
        XCTAssertTrue(check.warning)
        XCTAssertNil(check.verified)
        f.identity = local
        f.identityFailure = .keyUnavailable
        await check.start()
        XCTAssertFalse(fetched)
        XCTAssertEqual(check.phase, .missingKey)
    }

    private func compare(_ review: PeerVerification) async {
        for index in 0..<16 { review.toggle(index) }
        await review.confirm()
    }
}

@MainActor
private final class PeerFixture {
    let profile: CallDeployment
    var identity: PeerIdentity
    var directory: PeerDirectory
    let memory = MemoryPeers()
    var invalidations = 0
    var idle = true
    var onRead: (() -> Void)?
    var delay: (() async -> Void)?
    var identityFailure: IdentityError?
    var directoryFailure: V3Error?

    init(_ profile: CallDeployment = .standard, _ person: Person = .john) {
        self.profile = profile
        let john = Data(repeating: 17, count: 1952)
        let mark = Data(repeating: 34, count: 1952)
        identity = PeerIdentity(installation: UUID().uuidString, person: person,
                                origin: profile.approval.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
                                publicKey: person == .john ? john : mark)
        directory = PeerDirectory(approvalOrigin: profile.approval, mediaOrigin: profile.media, entries: [
            .init(slot: 1, mlDsaPublicKey: john), .init(slot: 2, mlDsaPublicKey: mark)
        ])
    }
    func replacePeer() { directory.entries[1].mlDsaPublicKey[0] ^= 1 }
    func review() -> PeerVerification {
        let store = VerifiedPeerStore(profile: profile, storage: memory, invalidate: { self.invalidations += 1 })
        return PeerVerification(store: store, identity: {
            if let failure = self.identityFailure { throw failure }
            return self.identity
        }, directory: {
            await self.delay?()
            self.onRead?()
            if let failure = self.directoryFailure { throw failure }
            return self.directory
        }, idle: { self.idle })
    }
}

@MainActor
private final class MemoryPeers: PeerStorage {
    enum Fault { case firstWrite, beforeRecord, afterRecord, badReadback, commit, lastRead }
    var items = [PeerItem: Data]()
    var fault: Fault?
    var locked = false
    var veto: String?
    var writes = 0

    func read(_ item: PeerItem) throws -> Data? {
        if locked || (fault == .lastRead && writes == 3) { throw IdentityError.storage }
        if fault == .badReadback && item == .record && writes == 2 { return Data([0]) }
        return items[item]
    }

    func write(_ data: Data, to item: PeerItem) throws {
        writes += 1
        if locked || (fault == .firstWrite && writes == 1) || (fault == .beforeRecord && writes == 2) ||
            (fault == .commit && writes == 3) { throw IdentityError.storage }
        items[item] = data
        if fault == .afterRecord && writes == 2 { throw IdentityError.storage }
    }
}
#endif
