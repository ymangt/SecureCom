import AVFAudio
import Foundation
import LocalAuthentication
import Security
import SwiftUI
import UIKit
import XCTest
@testable import SecureCom

final class CallModelTests: XCTestCase {
    @MainActor
    func testApplicationRejectsOnlyKeyboardExtensions() throws {
        // Exercise the delegate installed by SwiftUI, including the forwarding path.
        let application = UIApplication.shared
        let delegate = try XCTUnwrap(application.delegate)
        let other = UIApplication.ExtensionPointIdentifier(rawValue: "test.unrelated-extension")
        XCTAssertEqual(delegate.application?(application, shouldAllowExtensionPointIdentifier: .keyboard), false)
        XCTAssertEqual(delegate.application?(application, shouldAllowExtensionPointIdentifier: other), true)
    }

    #if DEBUG
    @MainActor
    func testBoundedBurstAndLateOwner() async throws {
        let prior = Diagnostics.current
        defer { Diagnostics.current=prior }
        for capacity in [16,64,128,256] {
            let folder=URL.temporaryDirectory.appending(path:UUID().uuidString)
            let log=try XCTUnwrap(Diagnostics(run:String(repeating:"b",count:32),source:"A",directory:folder,capacity:capacity))
            Diagnostics.current=log
            Diagnostics.$owningEpoch.withValue("old") {
                Diagnostics.current?.record(.tap,.end)
            }
            for _ in 0..<100 { log.nextMarker() }
            log.stop()
            await log.drain()
            XCTAssertEqual(log.mark,100)
            if capacity>=128 { XCTAssertEqual(log.drops,0) }
            else { XCTAssertGreaterThan(log.drops,0) }
            let bytes=try Data(contentsOf:folder.appending(path:"A-\(log.epoch).ndjson"))
            XCTAssertFalse(String(decoding:bytes,as:UTF8.self).contains("\"tap\""))
            try FileManager.default.removeItem(at:folder)
        }
    }

    @MainActor
    private func captured(_ body: () async throws -> Void) async throws -> [[String: Any]] {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let log = try XCTUnwrap(Diagnostics(run: String(repeating: "a", count: 32), source: "A", directory: dir))
        let prior = Diagnostics.current
        Diagnostics.current = log
        defer {
            log.stop()
            Diagnostics.current = prior
            try? FileManager.default.removeItem(at: dir)
        }
        try await body()
        log.stop()
        await log.drain()
        XCTAssertFalse(log.failed)
        XCTAssertEqual(log.drops, 0)
        let url = dir.appending(path: "A-\(log.epoch).ndjson")
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["test-enrollment", "test-room-access", "approved-call", "FAKE-SECRET", "example.test", "127.0.0.1", "test-session"] {
            XCTAssertFalse(text.contains(secret))
        }
        let events = try data.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(events.first?["kind"] as? String, "begin")
        XCTAssertEqual(events.last?["kind"] as? String, "end")
        XCTAssertEqual(events.compactMap { $0["seq"] as? Int }, Array(1...events.count))
        return events
    }

    @MainActor
    func testAttemptEvidenceIsTypedAndSetupIsNotAnExchange() async throws {
        let id = String(repeating: "a", count: 32)
        let alias = String(id.prefix(24))
        func decode(_ fields: [String: Any]) -> Bool {
            var object: [String: Any] = ["v": 2, "source": "A", "run": id, "epoch": id,
                "wall": 1, "ms": 1, "seq": 1, "op": 1, "call": alias]
            object.merge(fields) { _, new in new }
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let row = try? JSONDecoder().decode(RunEvent.self, from: data) else { return false }
            return row.valid
        }
        let results: [[String: Any]] = [
            ["kind":"approvalSubmission", "reason":"submitted"],
            ["kind":"authorityResult", "reason":"confirmed"],
            ["kind":"recordVerification", "reason":"success", "slot":2],
            ["kind":"handshake", "reason":"started"],
            ["kind":"bilateralAccept", "reason":"success"],
            ["kind":"attemptCanceled", "reason":"expired", "deadline":1000],
            ["kind":"audioOff", "reason":"confirmed", "mic":false, "live":false, "running":false],
        ]
        for row in results {
            XCTAssertTrue(decode(row))
            for change: [String:Any] in [["v":1], ["v":3], ["source":"N"], ["op":0], ["call":id],
                                         ["kind":"relay"], ["kind":"unknownKind"], ["reason":"storage"],
                                         ["req":alias], ["packets":42], ["mic":true]] {
                XCTAssertFalse(decode(row.merging(change) { _, new in new }))
            }
        }
        XCTAssertFalse(decode(["kind":"recordVerification", "reason":"success"]))
        XCTAssertFalse(decode(["kind":"audioOff", "reason":"confirmed"]))
        XCTAssertTrue(decode(["v":1, "kind":"send", "route":"register", "req":alias]))
        XCTAssertFalse(decode(["kind":"send", "route":"register", "req":alias]))
        XCTAssertTrue(decode(["kind":"send", "route":"relayPush", "req":alias]))
        XCTAssertFalse(decode(["v":1, "kind":"send", "route":"relayPush", "req":alias]))
        XCTAssertTrue(decode(["kind":"applied", "termination":"invitationExpired"]))
        XCTAssertFalse(decode(["v":1, "kind":"applied", "termination":"invitationExpired"]))
        XCTAssertTrue(decode(["v":1, "kind":"applied", "termination":"approvalExpired"]))
        let events = try await captured {
            let fixture = try CallFixture(enrolled: false)
            defer { fixture.clear() }
            fixture.model.serverAddress = "http://127.0.0.1:8787"
            fixture.model.code = "first"
            await fixture.model.register()
            XCTAssertEqual(fixture.backend.registrations.count, 1)
        }
        XCTAssertTrue(events.allSatisfy { $0["v"] as? Int == 2 && $0["route"] as? String != "register" })
    }

    @MainActor
    func testDiagnosticLaunchRequiresExistingEnrollmentAndExplicitPhoneConsent() async throws {
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let run = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let args = ["app", "--sc-run", run, "A", server.absoluteString]
        let setup = CaptureRegistry()
        setup.prepareLaunch(server: nil, args: args)
        setup.prepareLaunch(server: server, args: args)
        XCTAssertNil(setup.active)
        XCTAssertNil(setup.manual)
        let wrong = CaptureRegistry()
        wrong.prepareLaunch(server: URL(string: "http://127.0.0.1:8788"), args: args)
        XCTAssertNil(wrong.active)
        XCTAssertNil(wrong.manual)
        let phone = CaptureRegistry()
        phone.prepareLaunch(server: server, args: args, allowSimulatorAutomation: false)
        XCTAssertNil(phone.active)
        XCTAssertEqual(phone.manual?.run, run)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Diagnostics.folder(for: run).path))
        phone.startManual(server: server)
        XCTAssertNil(phone.manual)
        let log = try XCTUnwrap(phone.active)
        log.stop()
        await log.drain()
        XCTAssertFalse(log.failed)
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: Diagnostics.folder(for: run).path))
    }

    @MainActor
    func testDiagnosticsObserveBothIOS27AudioNotifications() async throws {
        let run = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let log = try XCTUnwrap(Diagnostics(run: run, source: "A"))
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
        center.post(name: AVAudioSession.resumptionRecommendationNotification, object: nil)
        // Wait for the two records, independently of concurrent network path events.
        var reasons: [Cause] = []
        let deadline = ContinuousClock.now + .seconds(3)
        while reasons.count < 2, !log.failed, ContinuousClock.now < deadline {
            await Task.yield()
            guard let data = try? Data(contentsOf: log.epochFile) else { continue }
            reasons = data.split(separator: 10).compactMap { line in
                let event = try? JSONDecoder().decode(RunEvent.self, from: Data(line))
                return event?.kind == .interruption ? event?.reason : nil
            }
        }
        log.stop()
        await log.drain()
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        XCTAssertFalse(log.failed)
        XCTAssertTrue(reasons.contains(.inactive))
        XCTAssertTrue(reasons.contains(.recommendation))
    }

    @MainActor
    func testDiagnosticIDsKeepWireFormatAndStaySeparateFromAuthorization() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = try XCTUnwrap(URL(string: "https://approval.example.test:8788"))
        let run = "00112233445566778899aabbccddeeff"
        let log = try XCTUnwrap(Diagnostics(run: run, source: "A", server: server, directory: directory))
        XCTAssertEqual(log.alias("ffeeddccbbaa99887766554433221100"), "3c0eac5435221c47278d1c3a")
        var first = URLRequest(url: server)
        first.setValue("Bearer test-only", forHTTPHeaderField: "Authorization")
        var second = URLRequest(url: server)
        var unrelated = URLRequest(url: server)
        let firstAlias = log.link(&first, server: server)
        let secondAlias = log.link(&second, server: server)
        _ = log.link(&unrelated, server: URL(string: "https://other.example.test:8788"))
        log.stop()
        await log.drain()

        XCTAssertFalse(log.failed)
        XCTAssertTrue(log.epoch.scHex())
        XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer test-only")
        XCTAssertNil(second.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(unrelated.value(forHTTPHeaderField: "X-SC-Observation"))
        var ids: Set<String> = [log.epoch]
        for (request, alias) in [(first, firstAlias), (second, secondAlias)] {
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "X-SC-Observation"))
            let id = String(header.suffix(32))
            XCTAssertTrue(id.scHex())
            XCTAssertEqual(header, "\(run).A.\(id)")
            XCTAssertEqual(alias, log.alias(id))
            XCTAssertTrue(ids.insert(id).inserted)
        }
    }

    @MainActor
    func testDiagnosticSimulatorLaunchAndOfflineStop() async throws {
        #if targetEnvironment(simulator)
        let run = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let registry = CaptureRegistry()
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        registry.prepareLaunch(server: server, args: ["app", "--sc-run", run, "A"])
        let log = try XCTUnwrap(registry.active)
        log.connection = "Offline · saving locally"
        var request = URLRequest(url: server)
        XCTAssertNotNil(log.link(&request, server: server))
        log.stop()
        log.stop(.remote)
        XCTAssertNil(log.automaticTransfer)
        XCTAssertNil(log.link(&request, server: server))
        await log.drain()
        XCTAssertFalse(log.failed)
        XCTAssertEqual(log.loggingDetail, "Saved on this phone")
        await log.deleteRun()
        XCTAssertTrue(log.deleted)
        #endif
    }

    @MainActor
    func testDiagnosticManagedTicketNeedsConsentAndMatchingServer() throws {
        #if targetEnvironment(simulator)
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let until = Int(Date().timeIntervalSince1970 * 1000) + 60000
        let ticket = CollectionTicket(v: 1, run: id, source: "B", epoch: id, launch: id,
            token: id+id, pin: id+id, destination: URL(string: "https://127.0.0.1:18444")!,
            approval: server, until: until, expires: until+900000, probes: true, recovery: false, command: nil)
        let file = URL.temporaryDirectory.appending(path: "sc-\(id).json")
        try JSONEncoder().encode(ticket).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let registry = CaptureRegistry()
        registry.prepareLaunch(server: server, args: ["app", "--sc-managed", id], allowSimulatorAutomation: false)
        XCTAssertNil(registry.active)
        XCTAssertNil(Diagnostics.join(ticket, server: URL(string: "http://127.0.0.1:8788")!, attached: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        #endif
    }

    @MainActor
    func testDiagnosticLocalVetoDuringMacDrainAndAfterSend() async throws {
        let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        for attempted in [false, true] {
            let log = try XCTUnwrap(Diagnostics(run: String(repeating: "d", count: 32), source: "B", directory: dir))
            log.stop(.remote)
            let permit = try XCTUnwrap(log.automaticTransfer)
            if attempted {
                await log.drain()
                try permit.authorizeFile()
            }
            XCTAssertTrue(log.canStop)
            log.stop()
            log.stop()
            XCTAssertThrowsError(try permit.authorizeFile())
            XCTAssertFalse(log.canStop)
            XCTAssertEqual(log.connection, attempted ? "Transfer cancelled" : "Kept locally")
            await log.drain()
            XCTAssertFalse(log.failed)
            let data = try Data(contentsOf: dir.appending(path: "B-\(log.epoch).ndjson"))
            let events = try data.split(separator: 10).map { try JSONDecoder().decode(RunEvent.self, from: Data($0)) }
            XCTAssertEqual(events.filter { $0.kind == .end }.count, 1)
            XCTAssertEqual(events.last?.kind, .end)
        }
        let complete = TransferConsent()
        complete.finish()
        complete.cancel()
        XCTAssertFalse(complete.cancelled)
        XCTAssertThrowsError(try complete.authorizeFile())
    }

    @MainActor
    func testCaptureRefusesBadRunAndSurfacesWriterFailure() async throws {
        XCTAssertNil(Diagnostics(run: "FAKE-SECRET", source: "A"))
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let log = try XCTUnwrap(Diagnostics(run: String(repeating: "a", count: 32), source: "B", directory: file))
        await log.drain()
        XCTAssertTrue(log.failed)
        var request = URLRequest(url: URL(string: "https://example.test")!)
        XCTAssertNil(log.link(&request))
    }
    #endif
    @MainActor
    func testEligibilityRequiresEnclaveAndFaceIDAndDistinguishesTemporaryFailures() {
        XCTAssertNoThrow(try DeviceIdentity.requireFaceID(enclave: true, type: .faceID, available: true, error: nil))
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: false, type: .faceID, available: true, error: nil)) {
            XCTAssertEqual($0 as? IdentityError, .unsupportedDevice)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .touchID, available: true, error: nil)) {
            XCTAssertEqual($0 as? IdentityError, .unsupportedDevice)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .faceID, available: false,
                                                            error: .biometryLockout)) {
            XCTAssertEqual($0 as? IdentityError, .lockedOut)
        }
        XCTAssertThrowsError(try DeviceIdentity.requireFaceID(enclave: true, type: .none, available: false,
                                                            error: .biometryNotAvailable)) {
            XCTAssertEqual($0 as? IdentityError, .biometryUnavailable)
        }
    }

    @MainActor
    func testEligibilityRecheckedBeforeConsumingCodeAndDoesNotHideExistingEnrollment() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        fixture.identity.eligibilityError = .unsupportedDevice
        let model = CallModel(defaults: fixture.defaults, identity: fixture.identity,
                              requestData: fixture.backend.response)
        XCTAssertEqual(model.installationIssue, .unsupportedDevice)
        fixture.identity.eligibilityError = nil
        model.checkInstallation()
        model.code = "first"
        fixture.identity.eligibilityError = .lockedOut
        await model.register()
        XCTAssertEqual(model.installationIssue, .lockedOut)
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertEqual(fixture.identity.keyRequests, 0)
        fixture.identity.eligibilityError = nil
        model.checkInstallation()
        await model.register()
        XCTAssertEqual(fixture.backend.registrations.count, 1)
        fixture.identity.eligibilityError = .biometryUnavailable
        let restored = CallModel(defaults: fixture.defaults, identity: fixture.identity,
                                 requestData: fixture.backend.response)
        XCTAssertNotNil(restored.enrollment)
        XCTAssertNil(restored.installationIssue)
    }

    @MainActor
    func testLockedInstallationCannotRegisterAndRecoversOnUnlock() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        fixture.identity.readError = .storage
        let model = CallModel(defaults: fixture.defaults, identity: fixture.identity,
                              requestData: fixture.backend.response)
        XCTAssertEqual(model.installationIssue, .storage)
        XCTAssertNil(model.pollID)
        model.code = "unused"
        await model.register()
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        model.sceneChanged(.background)
        fixture.identity.readError = nil
        model.sceneChanged(.active)
        XCTAssertNil(model.installationIssue)
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertEqual(model.code, "")
        XCTAssertNotNil(model.pollID)
    }

    @MainActor
    func testPhoneDeploymentRequiresExactOrigins() throws {
        let approval = "https://calls.example.test:8788"
        let media = "wss://media.example.test"
        let policy = try XCTUnwrap(DeploymentPolicy(approval: approval, media: media))
        XCTAssertTrue(policy.matchesApproval(try XCTUnwrap(URL(string: approval))))
        XCTAssertTrue(policy.matchesMedia(media))
        XCTAssertFalse(policy.matchesApproval(try XCTUnwrap(URL(string: "https://calls.example.test:8789"))))
        XCTAssertFalse(policy.matchesMedia(media + ".other.test"))
        XCTAssertFalse(policy.matchesMedia(media + ":9443"))
        XCTAssertNil(DeploymentPolicy(approval: "https://calls.example.test", media: media))
        for suffix in ["/", "/path", "#", "?x", ":00443", "@other.test", "/..", "%2F"] {
            XCTAssertNil(DeploymentPolicy(approval: approval + suffix, media: media))
            XCTAssertNil(DeploymentPolicy(approval: approval, media: media + suffix))
        }
        XCTAssertNil(DeploymentPolicy(approval: "", media: media))
        XCTAssertNil(DeploymentPolicy(approval: approval, media: "ws://media.example.test"))
        XCTAssertNil(DeploymentPolicy(approval: "http://127.0.0.1:8787", media: media))
        XCTAssertTrue(DeploymentPolicy.allowsMedia("ws://127.0.0.1:17880"))
        XCTAssertFalse(DeploymentPolicy.allowsMedia("ws://localhost.example.test"))
        XCTAssertFalse(DeploymentPolicy.allowsMedia("ws://127.0.0.1@other.test"))
    }
    @MainActor
    func testBoundRetryAfterRestartKeepsKeysAndRequiresOriginalSelection() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        func launch() -> CallModel {
            CallModel(defaults: fixture.defaults,
                      identity: DeviceIdentity(defaults: fixture.defaults, service: service),
                      requestData: fixture.backend.response)
        }
        let first = launch()
        first.person = .mark
        first.code = "first"
        fixture.backend.loseRegistrationResponse = true
        await first.register()
        XCTAssertNil(first.enrollment)
        let next = launch()
        next.person = .john
        next.code = "corrected"
        fixture.backend.loseRegistrationResponse = false
        await next.register()
        XCTAssertEqual(next.message, IdentityError.pendingMismatch.errorDescription)
        XCTAssertNil(next.installationIssue)
        next.person = .mark
        next.serverAddress = "http://localhost:18787"
        await next.register()
        XCTAssertEqual(fixture.backend.registrations.count, 1)
        next.serverAddress = first.serverAddress
        await next.register()
        let attempts = fixture.backend.registrations
        XCTAssertEqual(attempts.count, 2)
        for field in ["session","mlDsaPublicKey","ecdsaPublicKey"] {
            XCTAssertNotNil(attempts.first?[field])
            XCTAssertEqual(attempts.first?[field], attempts.last?[field])
        }
        XCTAssertEqual(attempts.last?["code"], "corrected")
        let restored = launch()
        XCTAssertEqual(restored.enrollment?.person, .mark)
        XCTAssertEqual(restored.enrollment?.session, attempts.first?["session"])
        XCTAssertEqual(restored.enrollment?.server.absoluteString, first.serverAddress)
    }

    @MainActor
    func testLegacyPendingRequiresRecoveryAndCompletedEnrollmentStillLoads() throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        _ = try identity.mlDsaPublicKey()
        let id = try XCTUnwrap(fixture.defaults.string(forKey: "installation.id"))
        let session = String(repeating: "c", count: 64)
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        var item: [String: Any] = query
        item[kSecAttrAccount as String] = "\(id).approval-v2-registration"
        item[kSecValueData as String] = Data(session.utf8)
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try identity.enrollment()) { XCTAssertEqual($0 as? IdentityError, .legacyPending) }
        XCTAssertThrowsError(try identity.registrationSession(server: server, person: .john))
        item[kSecAttrAccount as String] = "\(id).approval-v2-session"
        item[kSecValueData as String] = try JSONEncoder().encode(Enrollment(person: .john, server: server, session: session, ecdsaEnrolled: false))
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(try identity.enrollment()?.person, .john)
    }

    @MainActor
    func testKeychainPreservesPendingBindingAndRejectsOrphanedAndDamagedItems() throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        XCTAssertNil(try identity.enrollment())
        let key = try identity.mlDsaPublicKey()
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8787"))
        let session = try identity.registrationSession(server: server, person: .john)
        let retry = DeviceIdentity(defaults: fixture.defaults, service: service)
        XCTAssertNil(try retry.enrollment())
        XCTAssertEqual(try retry.mlDsaPublicKey(), key)
        XCTAssertEqual(try retry.registrationSession(server: server, person: .john), session)
        XCTAssertThrowsError(try retry.registrationSession(server: server, person: .mark)) {
            XCTAssertEqual($0 as? IdentityError, .pendingMismatch)
        }
        let other = try XCTUnwrap(URL(string: "http://localhost:18787"))
        XCTAssertThrowsError(try retry.registrationSession(server: other, person: .john)) {
            XCTAssertEqual($0 as? IdentityError, .pendingMismatch)
        }
        XCTAssertThrowsError(try retry.save(Enrollment(person: .mark, server: server, session: session, ecdsaEnrolled: false)))
        let id = try XCTUnwrap(fixture.defaults.string(forKey: "installation.id"))
        fixture.defaults.removeObject(forKey: "installation.id")
        XCTAssertThrowsError(try retry.enrollment()) { XCTAssertEqual($0 as? IdentityError, .invalidBinding) }
        XCTAssertNil(fixture.defaults.string(forKey: "installation.id"))
        fixture.defaults.set(id, forKey: "installation.id")
        var item: [String: Any] = query
        item[kSecAttrAccount as String] = "\(id).approval-v2-session"
        item[kSecValueData as String] = Data("invalid JSON".utf8)
        XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
        XCTAssertThrowsError(try retry.enrollment()) { XCTAssertEqual($0 as? IdentityError, .invalidBinding) }
        XCTAssertEqual(try retry.mlDsaPublicKey(), key)
        XCTAssertEqual(try retry.registrationSession(server: server, person: .john), session)
    }

    @MainActor
    func testMissingRequiredKeyBlocksSetup() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let service = "SecureComTests.\(UUID().uuidString)"
        let query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
        defer { SecItemDelete(query as CFDictionary) }
        let identity = DeviceIdentity(defaults: fixture.defaults, service: service)
        let server = try XCTUnwrap(fixture.identity.saved?.server)
        let session = try identity.registrationSession(server: server, person: .john)
        try identity.save(Enrollment(person: .john, server: server, session: session, ecdsaEnrolled: false))
        let blocked = CallModel(defaults: fixture.defaults, identity: identity,
                                requestData: fixture.backend.response)
        XCTAssertEqual(blocked.installationIssue, .keyUnavailable)
        await blocked.register()
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertEqual(SecItemDelete(query as CFDictionary), errSecSuccess)
        blocked.checkInstallation()
        XCTAssertEqual(blocked.installationIssue, .invalidBinding)
    }

    @MainActor
    func testFaceIDFailuresGiveDistinctRecoveryInstructions() {
        XCTAssertEqual(IdentityError.authentication(.biometryLockout), .lockedOut)
        XCTAssertEqual(IdentityError.authentication(.biometryNotEnrolled), .faceIDRequired)
        XCTAssertEqual(IdentityError.authentication(.biometryNotAvailable), .biometryUnavailable)
        XCTAssertEqual(IdentityError.authentication(.passcodeNotSet), .passcodeRequired)
        XCTAssertEqual(IdentityError.authentication(.userFallback), .canceled)
    }

    @MainActor
    func testRegistrationKeepsSubmittedIdentityAfterEditsAndRelaunch() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        model.person = .john
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = " first "
        backend.beforeRegistrationResponse = {
            XCTAssertTrue(model.busy)
            model.person = .mark
            model.serverAddress = "https://other.test"
            model.code = "second"
            await model.register()
        }
        await model.register()
        await model.register() // A queued tap may run just after the first request succeeds.
        XCTAssertEqual(backend.registrations.count, 1)
        XCTAssertEqual(backend.registrations.first?["user"], "John")
        XCTAssertEqual(backend.registrations.first?["code"], "first")
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertEqual(model.code, "")
        let restored = CallModel(defaults: fixture.defaults, identity: fixture.identity,
                                 requestData: backend.response)
        XCTAssertEqual(restored.enrollment?.server.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(restored.enrollment?.person, .john)
        XCTAssertEqual(restored.enrollment?.person.peer, .mark)
        XCTAssertEqual(restored.enrollment?.session, backend.registrations.first?["session"])
    }

    @MainActor
    func testFailedSetupCanBeCorrectedBeforeRegistration() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        model.serverAddress = "bad address"
        model.code = "first"
        await model.register()
        XCTAssertNotNil(model.message)
        XCTAssertTrue(fixture.backend.registrations.isEmpty)
        XCTAssertFalse(model.busy)
        model.person = .mark
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = "corrected"
        await model.register()
        XCTAssertEqual(fixture.backend.registrations.first?["code"], "corrected")
        XCTAssertEqual(model.enrollment?.person, .mark)
        XCTAssertNil(model.message)
    }

    @MainActor
    func testRegistrationCanRetryLostResponseWithSameBinding() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        model.serverAddress = "http://127.0.0.1:8787"
        model.code = "first"
        fixture.backend.loseRegistrationResponse = true
        await model.register()
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.enrollment)
        XCTAssertNil(fixture.identity.saved)
        XCTAssertNotNil(model.message)
        fixture.backend.loseRegistrationResponse = false
        await model.register()
        let requests = fixture.backend.registrations
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        XCTAssertEqual(model.enrollment?.person, .john)
        XCTAssertNil(model.message)
    }
}

@MainActor
private final class CallFixture {
    private let suite: String
    let defaults: UserDefaults
    let backend = ApprovalServiceStub()
    let identity = IdentityStub()
    let model: CallModel

    init(enrolled: Bool = true) throws {
        let suite = "SecureComTests.\(UUID().uuidString)"
        self.suite = suite
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if enrolled {
            identity.saved = Enrollment(person: .john, server: URL(string: "http://127.0.0.1:8787")!,
                                        session: String(repeating: "b", count: 64), ecdsaEnrolled: false)
        }
        model = CallModel(defaults: defaults,
                          identity: identity, requestData: backend.response)
    }

    func clear() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private final class IdentityStub: CallIdentity {
    func pairingIdentity() throws -> PeerIdentity? { nil }
    var duringAuthentication: (() async -> Void)?
    private(set) var signatures = 0
    var saved: Enrollment?
    var readError: IdentityError?
    var signError: IdentityError?
    var eligibilityError: IdentityError?
    private(set) var keyRequests = 0
    func checkEligibility() throws {
        if let eligibilityError { throw eligibilityError }
    }
    func enrollment() throws -> Enrollment? {
        if let readError { throw readError }
        return saved
    }
    func save(_ enrollment: Enrollment) { saved = enrollment }
    func registrationSession(server: URL, person: Person) -> String { "test-session" }
    func mlDsaPublicKey() -> Data {
        keyRequests += 1
        return Data([1])
    }
    func ecdsaPublicKey() -> Data { Data([2]) }
    func signingFingerprint() -> String? { nil }
    func sign(_ payload: String, includeECDSA: Bool,
              beforeSigning: @MainActor () async throws -> Void, record: (String, Duration) -> Void) async throws -> ApprovalSignatures {
        await duringAuthentication?()
        try await beforeSigning()
        if let signError { throw signError }
        signatures += 1
        return ApprovalSignatures(mlDsa: Data([3]), ecdsa: nil)
    }
}

@MainActor
private final class ApprovalServiceStub {
    var beforeRegistrationResponse: (() async -> Void)?
    var loseRegistrationResponse = false
    private(set) var registrations: [[String: String]] = []

    func response(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.lastPathComponent, "register")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-SC-Observation"))
        let registration = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        registrations.append(registration)
        let pending = beforeRegistrationResponse
        beforeRegistrationResponse = nil
        await pending?()
        if loseRegistrationResponse { throw URLError(.timedOut) }
        let body: [String: Any] = ["session": try XCTUnwrap(registration["session"]), "ecdsaEnrolled": true]
        return (try JSONSerialization.data(withJSONObject: body),
                try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }
}
