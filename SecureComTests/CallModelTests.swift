import Foundation
import XCTest
@testable import SecureCom

final class CallModelTests: XCTestCase {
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
        let relaunched = CallModel(enrollment: model.enrollment, audio: relaunchedAudio, defaults: fixture.defaults,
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
    let model: CallModel

    init() throws {
        let suite = "SecureComTests.\(UUID().uuidString)"
        self.suite = suite
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let enrollment = Enrollment(person: .john, server: URL(string: "https://example.test")!,
                                    session: "test-enrollment", ecdsaEnrolled: false)
        model = CallModel(enrollment: enrollment, audio: audio, defaults: defaults,
                          requestData: backend.response)
    }

    func clear() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor
private final class ApprovalServiceStub {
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
