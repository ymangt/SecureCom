import CryptoKit
import Foundation
import Security
import XCTest
@testable import SecureCom

#if targetEnvironment(simulator)
@MainActor
final class PairingTests: XCTestCase {
    func testProfilesAreLocalAndEnrollmentComparisonDoesNotChangeSpelling() throws {
        let saved = "http://localhost:8787"
        for profile in [CallDeployment.standard, .iphone17] {
            XCTAssertEqual(profile.approval, "http://127.0.0.1:8787")
            XCTAssertEqual(profile.media, "ws://127.0.0.1:7880")
            XCTAssertTrue(profile.matches(approval: saved, media: "ws://localhost:7880"))
            XCTAssertTrue(profile.matches(approval: profile.approval, media: profile.media))
            for bad in ["http://localhost", saved + "/", saved + "?x", saved + "#", "http://localhost:08787",
                        "https://localhost:8787", "https://approval.invalid", "http://127.0.0.2:8787",
                        "http://127.0.0.1:8788", "http://user@localhost:8787", "http://LOCALHOST:8787"] {
                XCTAssertFalse(profile.matches(approval: bad, media: profile.media))
            }
            for bad in ["ws://localhost", "ws://localhost:7881", "ws://localhost:7880/",
                        "wss://127.0.0.1:7880", "ws://elsewhere:7880", "ws://127.0.0.1:07880"] {
                XCTAssertFalse(profile.matches(approval: saved, media: bad))
            }
        }
        let disposable = try XCTUnwrap(CallDeployment(approvalPort: 1024, mediaPort: 65535))
        XCTAssertTrue(disposable.matches(approval: "http://localhost:1024", media: "ws://127.0.0.1:65535"))
        XCTAssertFalse(disposable.matches(approval: saved, media: "ws://localhost:7880"))
        for invalid in [-1, 0, 1023, 65536, Int.max] {
            XCTAssertNil(CallDeployment(approvalPort: invalid, mediaPort: 7880))
            XCTAssertNil(CallDeployment(approvalPort: 8787, mediaPort: invalid))
        }
        XCTAssertNotNil(DeploymentPolicy(approval: "https://example.com:8787", media: "wss://media.example.com"))
        XCTAssertNil(DeploymentPolicy(approval: saved, media: "ws://localhost:7880"))
    }

    func testReadOnlyLookupBeforePendingAndCompletedEnrollment() throws {
        let store = try Installation()
        defer { store.clean() }
        let device = store.device
        XCTAssertNil(try device.pairingIdentity())
        XCTAssertNil(store.defaults.object(forKey: "installation.id"))
        XCTAssertTrue(try store.contents().isEmpty)
        let saved = try XCTUnwrap(URL(string: "http://localhost:8787"))
        let key = try device.mlDsaPublicKey()
        let token = try device.registrationSession(server: saved, person: .john)
        let pending = try store.contents()
        XCTAssertNil(try device.pairingIdentity())
        XCTAssertTrue(try store.contents() == pending)
        XCTAssertTrue(try device.registrationSession(server: saved, person: .john) == token)
        try device.save(Enrollment(person: .john, server: saved, session: token, ecdsaEnrolled: false))
        store.defaults.removeObject(forKey: "installation.hasEnrollment")
        let enrolled = try store.contents()
        let identity = try XCTUnwrap(device.pairingIdentity())
        XCTAssertTrue(identity.publicKey == key)
        XCTAssertEqual(identity.origin, saved.absoluteString)
        XCTAssertEqual(identity.person, .john)
        XCTAssertNil(store.defaults.object(forKey: "installation.hasEnrollment"))
        XCTAssertTrue(try store.contents() == enrolled)
        try store.remove("mldsa65-signing")
        let missing = try store.contents()
        XCTAssertThrowsError(try device.pairingIdentity()) { XCTAssertEqual($0 as? IdentityError, .keyUnavailable) }
        XCTAssertTrue(try store.contents() == missing)
        store.defaults.removeObject(forKey: "installation.id")
        XCTAssertThrowsError(try device.pairingIdentity()) { XCTAssertEqual($0 as? IdentityError, .invalidBinding) }
        XCTAssertNil(store.defaults.object(forKey: "installation.id"))
        XCTAssertTrue(try store.contents() == missing)
    }

    func testLegacyPendingAndCompletedRegistrationAndConflictsAreReadOnly() throws {
        for profile in [CallDeployment.standard, .iphone17] {
            let store = try Installation()
            defer { store.clean() }
            let key = try store.device.mlDsaPublicKey()
            let token = String(repeating: "a", count: 64)
            let server = try XCTUnwrap(URL(string: profile.approval))
            try store.insert("approval-v2-registration", Data(token.utf8))
            let pending = try store.contents()
            XCTAssertThrowsError(try store.device.pairingIdentity()) {
                XCTAssertEqual($0 as? IdentityError, .legacyPending)
            }
            XCTAssertTrue(try store.contents() == pending)
            try store.insert("approval-v2-session", JSONEncoder().encode(
                Enrollment(person: .mark, server: server, session: token, ecdsaEnrolled: true)))
            let done = try store.contents()
            let identity = try XCTUnwrap(store.device.pairingIdentity())
            XCTAssertEqual(identity.person, .mark)
            XCTAssertTrue(identity.publicKey == key)
            XCTAssertTrue(try store.contents() == done)
            try store.remove("approval-v2-registration")
            try store.insert("approval-v2-registration", Data(String(repeating: "b", count: 64).utf8))
            let conflict = try store.contents()
            XCTAssertThrowsError(try store.device.pairingIdentity()) {
                XCTAssertEqual($0 as? IdentityError, .invalidBinding)
            }
            XCTAssertTrue(try store.contents() == conflict)
        }
    }

    func testCompletedServerIssuedBearerSurvivesReadOnlyUpgrade() throws {
        // Before client-persisted registration sessions, the service issued
        // 32 random bytes as unpadded Base64url, with no pending item.
        let store = try Installation()
        defer { store.clean() }
        let key = try store.device.mlDsaPublicKey()
        let bearer = String(repeating: "_", count: 42) + "8"
        let url = try XCTUnwrap(URL(string: "http://localhost:8787"))
        let saved = Enrollment(person: .john, server: url, session: bearer, ecdsaEnrolled: false)
        try store.insert("approval-v2-session", JSONEncoder().encode(saved))
        let snapshot = try store.contents()
        let identity = try XCTUnwrap(store.device.pairingIdentity())
        XCTAssertTrue(identity.publicKey == key)
        let current = try XCTUnwrap(store.device.enrollment())
        let client = try V3Transport(profile: .standard, enrollment: current)
        let request = try client.request(.directory)
        XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + bearer)
        XCTAssertTrue(try store.contents() == snapshot)
    }

    func testPendingBindingCannotBeRetargetedEvenToApprovedAlias() throws {
        let store = try Installation()
        defer { store.clean() }
        let device = store.device
        _ = try device.mlDsaPublicKey()
        let server = try XCTUnwrap(URL(string: "http://localhost:8787"))
        let alias = try XCTUnwrap(URL(string: CallDeployment.standard.approval))
        let token = try device.registrationSession(server: server, person: .john)
        for (url, person) in [(alias, Person.john), (server, Person.mark)] {
            XCTAssertThrowsError(try device.registrationSession(server: url, person: person)) {
                XCTAssertEqual($0 as? IdentityError, .pendingMismatch)
            }
            try store.insert("approval-v2-session", JSONEncoder().encode(
                Enrollment(person: person, server: url, session: token, ecdsaEnrolled: false)))
            let before = try store.contents()
            XCTAssertThrowsError(try device.pairingIdentity()) {
                XCTAssertEqual($0 as? IdentityError, .invalidBinding)
            }
            XCTAssertTrue(try store.contents() == before)
            try store.remove("approval-v2-session")
        }
        XCTAssertTrue(try device.registrationSession(server: server, person: .john) == token)
        store.defaults.set(true, forKey: "installation.hasEnrollment")
        XCTAssertThrowsError(try device.pairingIdentity()) {
            XCTAssertEqual($0 as? IdentityError, .invalidBinding)
        }
    }

    func testRealKeychainComparisonSurvivesReloadAndWrongStoreWithoutTouchingEitherEnrollment() async throws {
        let profiles: [CallDeployment] = [.standard, .iphone17]
        for profile in profiles {
            let local = try Installation()
            let second = try Installation()
            let other = try Installation()
            defer { local.clean(); second.clean(); other.clean() }
            let me = try local.enroll(.john, profile)
            let peer = try second.enroll(.mark, profile)
            let wrong = try other.enroll(.mark, profile)
            let before = try [local.contents(), second.contents(), other.contents()]
            var directory = PeerDirectory(approvalOrigin: profile.approval, mediaOrigin: profile.media, entries: [
                .init(slot: 1, mlDsaPublicKey: me.publicKey), .init(slot: 2, mlDsaPublicKey: peer.publicKey)
            ])
            func render(_ installation: Installation) -> PeerVerification {
                let storage = KeychainPeers(service: installation.peerService, defaults: installation.defaults)
                let store = VerifiedPeerStore(profile: profile, storage: storage, invalidate: {})
                return PeerVerification(store: store, identity: installation.device.pairingIdentity,
                                        directory: { directory }, idle: { true })
            }
            let a = render(local), b = render(second)
            await a.start()
            await b.start()
            XCTAssertEqual(a.groups.count, 16)
            XCTAssertTrue(a.groups == b.groups)
            for review in [a, b] {
                for i in 0..<16 { review.toggle(i) }
                await review.confirm()
                XCTAssertEqual(review.phase, .verified)
            }
            for device in [local, second] {
                try device.assertPeerAttributes()
                let cold = render(device)
                await cold.start()
                XCTAssertEqual(cold.phase, .verified)
            }
            directory.entries[1].mlDsaPublicKey = wrong.publicKey
            let swapped = render(local)
            await swapped.start()
            XCTAssertNil(swapped.verified)
            XCTAssertTrue(swapped.warning)
            directory.entries[1].mlDsaPublicKey = peer.publicKey
            // Deleting the negative-only defaults flag cannot restore a revoked Keychain receipt.
            local.defaults.removeObject(forKey: local.peerService + ".blocked")
            let restored = render(local)
            await restored.start()
            XCTAssertTrue(restored.warning)
            XCTAssertNil(restored.verified)
            XCTAssertTrue(try [local.contents(), second.contents(), other.contents()] == before)
        }
    }
}

@MainActor
private struct Installation {
    let service = "test.securecom.pairing.\(UUID().uuidString)"
    let defaults: UserDefaults
    var device: DeviceIdentity { DeviceIdentity(defaults: defaults, service: service) }
    init() throws { defaults = try XCTUnwrap(UserDefaults(suiteName: service)) }

    var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }
    var peerService: String { service + ".peers" }
    var peerQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: peerService]
    }
    func assertPeerAttributes() throws {
        var search = peerQuery
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        search[kSecReturnAttributes as String] = true
        search[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(search as CFDictionary, &result), errSecSuccess)
        let rows = try XCTUnwrap(result as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertEqual(row[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertNotEqual(row[kSecAttrSynchronizable as String] as? Bool, true)
        }
    }
    func enroll(_ person: Person, _ profile: CallDeployment) throws -> PeerIdentity {
        let server = try XCTUnwrap(URL(string: profile.approval))
        _ = try device.mlDsaPublicKey()
        let session = try device.registrationSession(server: server, person: person)
        try device.save(Enrollment(person: person, server: server, session: session, ecdsaEnrolled: false))
        return try XCTUnwrap(device.pairingIdentity())
    }
    func insert(_ account: String, _ bytes: Data) throws {
        let id = try XCTUnwrap(defaults.string(forKey: "installation.id"))
        var item = query
        item[kSecAttrAccount as String] = id + "." + account
        item[kSecValueData as String] = bytes
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
    }
    func clean() {
        SecItemDelete(query as CFDictionary)
        SecItemDelete(peerQuery as CFDictionary)
        defaults.removePersistentDomain(forName: service)
    }
    func remove(_ name: String) throws {
        var item = query
        let id = try XCTUnwrap(defaults.string(forKey: "installation.id"))
        item[kSecAttrAccount as String] = "\(id).\(name)"
        XCTAssertEqual(SecItemDelete(item as CFDictionary), errSecSuccess)
    }
    func contents() throws -> [String: Data] {
        var all = query
        all[kSecMatchLimit as String] = kSecMatchLimitAll
        all[kSecReturnAttributes as String] = true
        all[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(all as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        XCTAssertEqual(status, errSecSuccess)
        let items = try XCTUnwrap(result as? [[String: Any]])
        var snapshot: [String: Data] = [:]
        for item in items {
            let name = try XCTUnwrap(item[kSecAttrAccount as String] as? String)
            snapshot[name] = try XCTUnwrap(item[kSecValueData as String] as? Data)
        }
        return snapshot
    }
}
#endif
