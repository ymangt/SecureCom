#if targetEnvironment(simulator)
import Foundation
import XCTest
@testable import SecureCom

/// All suspensions except the presence socket can deliberately outlive End.
/// A successful grant cannot be obtained through this fixture by default.
@MainActor
final class InitialAudioFixture: MicrophoneAccess {
    enum Point: String, CaseIterable {
        case permission, token, beginRead, begin, probes, activateRead, activate
        case receiptAck, releaseRead, release, progress
        case checkIn, renewal

        static var setup: [Self] { allCases.filter { ![.permission, .checkIn, .renewal].contains($0) } }
    }

    enum Fault: CaseIterable {
        case lostToken, origin, request, room, participant, recovery, crossedSession
        case sessionRevoked, presenceLost, oneProbe, earlyCapture, earlyPlayout, unsealed
        case senderReplaced, wrongGeneration, manualInput, missingReceiver, failedStart
    }

    let session = UUID().uuidString.lowercased()
    let credential = "synthetic-media-token-" + UUID().uuidString
    var enabled = false
    var granted = false
    var allow = false
    var fault: Fault?
    var pendingTrack = false
    var version: String?
    var ready = true
    var lease = 35_000
    var reads = 0
    var watchCount = 0
    var watchClosed = false
    var watchConflict = false
    var watchError: Error?
    var checks = [Bool]()
    var checkErrors = [Error]()
    var denyRenewal = false
    var noProgress = false
    var now: () -> ContinuousClock.Instant = { .now }
    var lastProof: InitialAudioSample.Proof?
    var refuseRenewal = false
    var advances: UInt64 = 0
    var watchEnd: AsyncStream<Void>.Continuation?
    var tokenRequests = [String]()
    var decisions = [InitialAudioGrant]()
    var began: Bool { !decisions.isEmpty }
    var hold = Set<Point>()
    var waiting = [Point: CheckedContinuation<Void, Never>]()
    var visits = [Point]()

    func clean() {
        hold.removeAll()
        for point in Array(waiting.keys) { resume(point) }
        watchEnd?.finish()
    }

    func wait(_ point: Point) async {
        visits.append(point)
        guard hold.remove(point) != nil else { return }
        await withCheckedContinuation { continuation in
            XCTAssertNil(waiting[point])
            waiting[point] = continuation
        }
    }

    func resume(_ point: Point) {
        waiting.removeValue(forKey: point)?.resume()
    }

    func request() async -> Bool {
        await wait(.permission)
        granted = allow
        return allow
    }

    func token(call: String, request: String, participant: String) async throws -> [String: Any] {
        guard enabled else {
            XCTFail("Unexpected token on the approval-only path")
            throw V3Error.invalid
        }
        tokenRequests.append(request)
        await wait(.token)
        if fault == .lostToken { throw URLError(.networkConnectionLost) }
        let other = UUID().uuidString.lowercased()
        var body: [String: Any] = [
            "callID": call, "requestID": fault == .request ? other : request,
            "url": fault == .origin ? "ws://127.0.0.1:9881" : CallDeployment.standard.media,
            "participant": fault == .participant ? other : participant,
            "room": "securecom-" + (fault == .room ? other : call),
            "presenceID": fault == .crossedSession ? request : session, "token": credential
        ]
        if fault == .recovery { body["recoveryID"] = other }
        return body
    }

    func watch(_ id: String) async throws {
        XCTAssertTrue(enabled)
        XCTAssertEqual(id, session)
        watchCount += 1
        let (stream, end) = AsyncStream<Void>.makeStream()
        watchEnd = end
        defer { watchClosed = true }
        for await _ in stream {}
        try Task.checkCancellation()
        if watchConflict { throw V3Error.response(409) }
        if let error = watchError { watchError = nil; throw error }
    }

    func view(_ base: [String: Any], session: String, renew: Bool) -> [String: Any] {
        XCTAssertTrue(enabled)
        XCTAssertEqual(session, self.session)
        var body = base
        body["audioSessionCurrent"] = fault != .sessionRevoked
        body["audioLeaseRenewed"] = renew && ready && !denyRenewal && fault != .sessionRevoked
        body["audioPresenceReady"] = ready && fault != .sessionRevoked && !(fault == .presenceLost && reads > 0)
        body["audioLeaseRemainingMs"] = lease
        return body
    }

    func read(renew: Bool) async throws {
        reads += 1
        if decisions.count >= 3 {
            checks.append(renew)
            await wait(.checkIn)
            if !checkErrors.isEmpty { throw checkErrors.removeFirst() }
            return
        }
        await wait(decisions.isEmpty ? .beginRead : decisions.count == 1 ? .activateRead : .releaseRead)
    }

    func advance(_ event: HandshakeEvent) async throws -> HandshakeStep {
        let stage: InitialAudioSample.Stage
        var outbound = [Data]()
        switch event {
        case .begin(let grant, let token):
            XCTAssertEqual(token, credential)
            decisions.append(grant)
            await wait(.begin)
            if fault == .missingReceiver { throw V3Error.invalid }
            stage = pendingTrack ? .binding : .probes
        case .poll where decisions.count == 1 && pendingTrack:
            pendingTrack = false
            stage = .probes
        case .poll where decisions.count == 1:
            await wait(.probes)
            stage = .refreshing
        case .activate(let grant):
            decisions.append(grant)
            await wait(.activate)
            stage = .confirmed
            outbound = [Data([5])]
        case .release(let grant):
            decisions.append(grant)
            await wait(.release)
            if fault == .failedStart || fault == .senderReplaced { throw V3Error.invalid }
            stage = .released
        case .renew(let grant):
            XCTAssertGreaterThanOrEqual(decisions.count, 3)
            XCTAssertEqual(grant.session, session)
            XCTAssertEqual(grant.revision, UInt64(decisions.count + 1))
            decisions.append(grant)
            await wait(.renewal)
            if refuseRenewal { throw V3Error.invalid }
            stage = .released
        case .poll where decisions.count >= 3:
            await wait(.progress)
            stage = .released
        default:
            XCTFail("Unexpected media event")
            throw V3Error.invalid
        }
        let released = stage == .released
        if released && visits.contains(.progress) && !noProgress {
            advances += 1
            let at = now()
            if lastProof?.at != at { lastProof = .init(at: at, sent: 3 + advances, inserted: advances) }
        }
        let delivered = advances > 0
        let beforeProof = stage == .probes || stage == .binding
        let count: UInt64 = beforeProof ? 0 : 3 + advances
        let sample = InitialAudioSample(
            stage: stage, generation: fault == .wrongGeneration && released ? 2 : 1,
            sealed: count, sent: fault == .unsealed && stage == .confirmed ? 2 : count,
            probes: beforeProof ? 0 : fault == .oneProbe ? 1 : 3,
            received: count, inserted: advances, capture: released || fault == .earlyCapture,
            systemInput: released && fault != .manualInput, playout: delivered || fault == .earlyPlayout,
            duplexProgress: lastProof
        )
        return .init(stage: .audio(sample), outbound: outbound)
    }
}
#endif
