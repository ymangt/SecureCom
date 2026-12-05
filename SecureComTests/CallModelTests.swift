import Foundation
import XCTest
@testable import SecureCom

final class CallModelTests: XCTestCase {
    @MainActor
    func testMicrophoneStaysOffWhenHangUpIsUnconfirmed() async throws {
        let suite = "SecureComTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let enrollment = Enrollment(person: .john, server: URL(string: "https://example.test")!,
                                    session: "test-enrollment", ecdsaEnrolled: false)
        let backend = ApprovalServiceStub()
        let audio = AudioClientSpy()
        let model = CallModel(enrollment: enrollment, audio: audio, defaults: defaults,
                              requestData: backend.response)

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
        let relaunched = CallModel(enrollment: enrollment, audio: relaunchedAudio, defaults: defaults,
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
private final class ApprovalServiceStub {
    var callID = "approved-call"
    var ended = false
    var confirmHangUp = false
    private(set) var tokenRequests = 0

    func response(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body: [String: Any]
        switch url.lastPathComponent {
        case "hangup":
            guard confirmHangUp else { throw URLError(.notConnectedToInternet) }
            ended = true
            body = state
        case "state":
            body = state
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
    let canRetry = false
    let receivedPackets: UInt64 = 0
    var trace: ((String, CallActivityStep?) -> Void)?
    private(set) var connectedCallID: String?
    private(set) var joinedCalls: [String] = []

    func join(callID: String, access: @MainActor () async throws -> AudioAccess) async {
        joinedCalls.append(callID)
        do {
            _ = try await access()
            connectedCallID = callID
        } catch {
            XCTFail("Unexpected audio access failure: \(error)")
        }
    }
}
