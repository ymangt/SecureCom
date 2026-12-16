import Foundation
import XCTest
@testable import SecureCom

final class CallModelTests: XCTestCase {
    @MainActor
    func testRegistrationKeepsSubmittedIdentityAfterEditsAndRelaunch() async throws {
        let fixture = try CallFixture(enrolled: false)
        defer { fixture.clear() }
        let model = fixture.model
        let backend = fixture.backend
        model.person = .john
        model.serverAddress = "https://example.test"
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
        XCTAssertEqual(restored.enrollment?.server.absoluteString, "https://example.test")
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
        model.serverAddress = "https://example.test"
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
        model.serverAddress = "https://example.test"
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

    @MainActor
    func testOlderPollCannotReopenEndedCall() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        fixture.backend.confirmHangUp = true
        fixture.backend.beforeStateResponse = {
            await model.endCall()
            XCTAssertTrue(model.state.ended)
        }
        await model.refresh()
        XCTAssertTrue(model.state.ended)
        XCTAssertNil(model.audioAttempt)
    }

    @MainActor
    func testPendingStopSuppressesDuplicateSubmitAndAudioRetry() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        let original = try XCTUnwrap(model.audioAttempt)
        fixture.backend.beforeHangUpResponse = {
            XCTAssertTrue(model.busy)
            XCTAssertTrue(model.awaitingEndConfirmation)
            await model.endCall()
            model.retryAudio()
            await model.runAudio(original)
            XCTAssertNil(model.audioAttempt)
        }
        await model.endCall()
        XCTAssertEqual(fixture.backend.endRequests, 1)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.awaitingEndConfirmation)
    }

    @MainActor
    func testDeniedAudioCanRetryOnceWithoutReusingAnOldAttempt() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        let denied = try XCTUnwrap(model.audioAttempt)
        fixture.audio.denyPermission = true
        await model.runAudio(denied)
        XCTAssertTrue(model.audio.canRetry)
        XCTAssertEqual(fixture.backend.tokenRequests, 0)

        fixture.audio.denyPermission = false
        model.retryAudio()
        let retry = try XCTUnwrap(model.audioAttempt)
        XCTAssertNotEqual(retry, denied)
        await model.runAudio(denied)
        await model.runAudio(retry)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertTrue(model.callConnected)

        fixture.backend.callID = "next-call"
        await model.refresh()
        await model.runAudio(retry)
        XCTAssertFalse(model.callConnected)
        XCTAssertEqual(fixture.backend.tokenRequests, 1)
        XCTAssertEqual(model.audioAttempt?.callID, "next-call")
    }

    @MainActor
    func testLostHangUpResponseWithLaterServerConfirmation() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let model = fixture.model
        await model.refresh()
        await model.endCall()
        XCTAssertNotNil(model.message)
        fixture.backend.ended = true
        await model.refresh()
        XCTAssertTrue(model.state.ended)
        XCTAssertFalse(model.awaitingEndConfirmation)
        // Characterize the stale operation error before changing recovery behavior.
        XCTAssertNotNil(model.message)
    }

    @MainActor
    func testMicrophoneStaysOffWhenHangUpIsUnconfirmed() async throws {
        let fixture = try CallFixture()
        defer { fixture.clear() }
        let (model, backend, audio) = (fixture.model, fixture.backend, fixture.audio)

        await model.refresh()
        let activeAttempt = try XCTUnwrap(model.audioAttempt)
        await model.runAudio(activeAttempt)
        XCTAssertEqual(audio.joinedCalls, [activeAttempt.callID])

        await model.endCall()
        XCTAssertTrue(model.awaitingEndConfirmation)
        XCTAssertNil(model.audioAttempt)
        await model.runAudio(activeAttempt)
        XCTAssertEqual(audio.joinedCalls, [activeAttempt.callID])
        XCTAssertEqual(backend.tokenRequests, 1)

        let relaunchedAudio = AudioClientSpy()
        let relaunched = CallModel(audio: relaunchedAudio, defaults: fixture.defaults, identity: fixture.identity,
                                   requestData: backend.response)
        await relaunched.refresh()
        XCTAssertNil(relaunched.audioAttempt)
        await relaunched.runAudio(activeAttempt)
        XCTAssertTrue(relaunchedAudio.joinedCalls.isEmpty)
        XCTAssertEqual(backend.tokenRequests, 1)

        backend.confirmHangUp = true
        await relaunched.endCall()
        XCTAssertTrue(relaunched.state.ended)
        XCTAssertNil(relaunched.audioAttempt)
        backend.callID = "new-call"
        backend.ended = false
        await relaunched.refresh()
        XCTAssertEqual(relaunched.audioAttempt?.callID, "new-call")
    }
}

@MainActor
private final class CallFixture {
    private let suite: String
    let defaults: UserDefaults
    let backend = ApprovalServiceStub()
    let audio = AudioClientSpy()
    let identity = IdentityStub()
    let model: CallModel

    init(enrolled: Bool = true) throws {
        let suite = "SecureComTests.\(UUID().uuidString)"
        self.suite = suite
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if enrolled {
            identity.saved = Enrollment(person: .john, server: URL(string: "https://example.test")!,
                                        session: "test-enrollment", ecdsaEnrolled: false)
        }
        model = CallModel(audio: audio, defaults: defaults, identity: identity,
                          requestData: backend.response)
    }

    func clear() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private final class IdentityStub: CallIdentity {
    var saved: Enrollment?
    func enrollment() -> Enrollment? { saved }
    func save(_ enrollment: Enrollment) { saved = enrollment }
    func registrationSession() -> String { "test-session" }
    func mlDsaPublicKey() -> Data { Data([1]) }
    func ecdsaPublicKey() -> Data { Data([2]) }
    func signingFingerprint() -> String? { nil }
    func sign(_ payload: String, includeECDSA: Bool,
              record: (String, Duration) -> Void) async throws -> ApprovalSignatures {
        ApprovalSignatures(mlDsa: Data([3]), ecdsa: nil)
    }
}

@MainActor
private final class ApprovalServiceStub {
    var beforeRegistrationResponse: (() async -> Void)?
    var loseRegistrationResponse = false
    private(set) var registrations: [[String: String]] = []
    var callID = "approved-call"
    var ended = false
    var confirmHangUp = false
    // One-shot hooks allow an intervening action while the captured response is pending.
    var beforeStateResponse: (() async -> Void)?
    var beforeHangUpResponse: (() async -> Void)?
    private(set) var endRequests = 0
    private(set) var tokenRequests = 0

    func response(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body: [String: Any]
        switch url.lastPathComponent {
        case "register":
            let registration = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
            registrations.append(registration)
            let pending = beforeRegistrationResponse
            beforeRegistrationResponse = nil
            await pending?()
            if loseRegistrationResponse { throw URLError(.timedOut) }
            body = ["session": try XCTUnwrap(registration["session"]), "ecdsaEnrolled": true]
        case "hangup":
            endRequests += 1
            let pending = beforeHangUpResponse
            beforeHangUpResponse = nil
            await pending?()
            guard confirmHangUp else { throw URLError(.notConnectedToInternet) }
            ended = true
            body = state
        case "state":
            body = state
            let pending = beforeStateResponse
            beforeStateResponse = nil
            await pending?()
        case "token":
            tokenRequests += 1
            body = ["url": "wss://example.test", "token": "test-room-access"]
        default:
            XCTFail("Unexpected approval service request")
            throw URLError(.unsupportedURL)
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: body), response)
    }

    private var state: [String: Any] {
        let verified = ["mlDsa": "verified", "ecdsa": "unavailable"]
        return ["callID": callID, "initiator": "John", "ended": ended,
                "roomAccess": !ended, "results": ["John": verified, "Mark": verified]]
    }
}

@MainActor
private final class AudioClientSpy: CallAudioClient {
    let status = "Test audio"
    var denyPermission = false
    private(set) var canRetry = false
    let receivedPackets: UInt64 = 0
    var trace: ((String, CallActivityStep?) -> Void)?
    private(set) var connectedCallID: String?
    private(set) var joinedCalls: [String] = []

    func join(callID: String, access: @MainActor () async throws -> AudioAccess) async {
        canRetry = denyPermission
        guard !denyPermission else { return }
        joinedCalls.append(callID)
        do {
            _ = try await access()
            connectedCallID = callID
        } catch {
            XCTFail("Unexpected audio access failure: \(error)")
        }
    }
}
