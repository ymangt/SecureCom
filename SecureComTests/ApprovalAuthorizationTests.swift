import CryptoKit
import Foundation
import Security
import XCTest
@testable import SecureCom

@MainActor
final class ApprovalAuthorizationTests: XCTestCase {
    func testEveryCheckpointAndSingleSubmission() async throws {
        for change in Change.allCases {
            let f = try SigningFixture(change)
            do {
                try await f.attempt()
                XCTAssertEqual(change, .valid)
            } catch {
                XCTAssertNotEqual(change, .valid)
            }
            XCTAssertEqual(f.prompts, change.beforePrompt ? 0 : 1, change.rawValue)
            XCTAssertEqual(f.signatures, change.signs ? 1 : 0, change.rawValue)
            XCTAssertEqual(f.submissions, change.submits ? 1 : 0, change.rawValue)
            XCTAssertEqual(f.owner.submitted != nil, change.submits)
            do {
                try await f.attempt()
                XCTFail("Repeated authorization")
            } catch {
                XCTAssertEqual(error as? ApprovalAuthorization.Refusal, .consumed)
            }
            XCTAssertLessThanOrEqual(f.signatures, 1)
            if change.submits {
                XCTAssertEqual(f.owner.submitted?.envelope.count, 224 + 3309 + 1974 + 6)
            }
        }
    }

    func testSuspendedPromptCannotBeReenteredOrOutliveRevocation() async throws {
        let f = try SigningFixture(.valid)
        let started = expectation(description: "prompt")
        var resume: CheckedContinuation<Void, Never>?
        f.prompt = { await withCheckedContinuation { resume = $0; started.fulfill() } }
        let task = Task { try await f.attempt() }
        await fulfillment(of: [started], timeout: 3)
        do { try await f.attempt(); XCTFail() } catch {
            XCTAssertEqual(error as? ApprovalAuthorization.Refusal, .consumed)
        }
        f.current = false
        try XCTUnwrap(resume).resume()
        do { try await task.value; XCTFail() } catch {}
        XCTAssertEqual(f.prompts, 1)
        XCTAssertEqual(f.signatures, 0)
        XCTAssertEqual(f.submissions, 0)
        XCTAssertNil(f.owner.submitted)
    }

    #if targetEnvironment(simulator)
    func testEnrolledSoftwareKeySignsTheValidatedBytesAndOptionalComparison() async throws {
        let name = "test.local.approval.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let device = DeviceIdentity(defaults: defaults, service: name)
        defer {
            let query = [kSecClass as String:kSecClassGenericPassword as String, kSecAttrService as String:name]
            SecItemDelete(query as CFDictionary)
            defaults.removePersistentDomain(forName: name)
        }
        let local = try device.mlDsaPublicKey()
        let optional = try P256.Signing.PublicKey(derRepresentation: device.ecdsaPublicKey())
        let url = try XCTUnwrap(URL(string: CallDeployment.standard.approval))
        let session = try device.registrationSession(server: url, person: .john)
        try device.save(Enrollment(person: .john, server: url, session: session, ecdsaEnrolled: true))
        let fixture = try SigningFixture(.valid)
        let owner = ApprovalAuthorization(challenge: fixture.challenge, publicKey: fixture.publicKey,
                                          ownKey: local, now: { 10_000 })
        try await owner.perform(check: {
            guard try device.pairingIdentity()?.publicKey == local else { throw IdentityError.keyUnavailable }
        }, refresh: {}, prepare: { challenge, _ in
            .init(callID: fixture.challenge.callID, publicKey: fixture.publicKey, payload: challenge.payload)
        }, sign: { text, before in
            try await device.sign(text, includeECDSA: true, beforeSigning: before, record: { _, _ in })
        }, submit: { signed in
            let bytes = Data(fixture.challenge.payload.utf8)
            let der = try XCTUnwrap(signed.signatures.ecdsa)
            XCTAssertTrue(try optional.isValidSignature(P256.Signing.ECDSASignature(derRepresentation: der), for: bytes))
            XCTAssertTrue(try MLDSA65.PublicKey(rawRepresentation: local).isValidSignature(signed.signatures.mlDsa, for: bytes))
        })
    }
    #endif
}

private enum Change: String, CaseIterable {
    case valid, before, badBytes, badDER, otherCall, otherOwner, expired, clockSkew, interrupted
    case replacedDuringPrompt, replacedAfterSigning, afterRefresh, wrongKey, beforeSubmit, lostReply
    var beforePrompt: Bool {
        [.before, .badBytes, .badDER, .otherCall, .otherOwner, .expired, .clockSkew].contains(self)
    }
    var signs: Bool { [.valid, .wrongKey, .beforeSubmit, .replacedAfterSigning, .lostReply].contains(self) }
    var submits: Bool { self == .valid || self == .lostReply }
}

@MainActor
private final class SigningFixture {
    let change: Change
    let challenge = V3Challenge(callID: UUID().uuidString.lowercased(), challengeID: UUID().uuidString.lowercased(),
                                issuedAt: 10000, expires: 70000, nonce: Data(repeating: 0, count: 32),
                                payload: "SecureCom approval v3\n" + String(repeating: "A", count: 202))
    let key: MLDSA65.PrivateKey
    let publicKey: Data
    var time: UInt64 = 10000
    var prompts = 0, signatures = 0, submissions = 0
    var current = true
    var prompt: (() async -> Void)?
    lazy var owner = ApprovalAuthorization(challenge: challenge, publicKey: publicKey,
                                            ownKey: key.publicKey.rawRepresentation, now: { [unowned self] in self.time })

    init(_ change: Change) throws {
        self.change = change
        key = try MLDSA65.PrivateKey()
        var header = Data([48,130,7,178,48,11,6,9,96,134,72,1,101,3,4,3,18,3,130,7,161,0])
        if change == .badDER { header[0] ^= 1 }
        publicKey = header + (try MLDSA65.PrivateKey()).publicKey.rawRepresentation
        if change == .expired { time = 70000 }
        if change == .clockSkew { time = 4999 }
        if change == .before { current = false }
    }

    func attempt() async throws {
        try await owner.perform(check: {
            if !self.current { throw IdentityError.invalidBinding }
        }, refresh: {
            if self.change == .afterRefresh { self.time = 70000 }
        }, prepare: { challenge, _ in
            var key = self.publicKey
            if self.change == .otherOwner ||
                (self.change == .replacedDuringPrompt && self.prompts > 0) ||
                (self.change == .replacedAfterSigning && self.signatures > 0) {
                key[22] ^= 1
            }
            return .init(callID: self.change == .otherCall ? challenge.challengeID : challenge.callID,
                         publicKey: key, payload: self.change == .badBytes ? challenge.payload + "\n" : challenge.payload)
        }, sign: { text, check in
            self.prompts += 1
            await self.prompt?()
            if self.change == .interrupted { self.current = false }
            try await check()
            self.signatures += 1
            if self.change == .beforeSubmit { self.time = 70000 }
            let key = try self.change == .wrongKey ? MLDSA65.PrivateKey() : self.key
            return ApprovalSignatures(mlDsa: try key.signature(for: Data(text.utf8)), ecdsa: nil)
        }, submit: { _ in
            self.submissions += 1
            if self.change == .lostReply { throw URLError(.networkConnectionLost) }
        })
    }
}
