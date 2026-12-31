#if targetEnvironment(simulator)
import SwiftUI
import XCTest
@testable import SecureCom

@MainActor
final class CallLifecycleTests: XCTestCase {
    private func until(_ label: String = "", file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while !condition() {
            if ContinuousClock.now >= end {
                XCTFail("Unreached boundary \(label)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testEndDuringEverySuspensionAndDuplicateApprovals() async throws {
        for point in AttemptFixture.Point.allCases where ![.watch, .close, .hangup, .call].contains(point) {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            XCTAssertTrue(model.canApprove)
            f.omitAccept = point == .poll
            f.badRelay = point == .eof
            f.hold = [point, .hangup]
            let rendered = f.id
            model.approveIntent(rendered)
            for _ in 0..<4 {
                let otherView = CallPresentation(model: model, person: .john)
                XCTAssertFalse(otherView.model.canApprove)
                model.approveIntent(rendered)
            }
            try await until(point.rawValue) { f.waiting[point] != nil }
            let signs = f.hits[.signing]
            let posts = f.hits[.approve]
            let starts = f.hits[.start]
            model.endCall(rendered)
            XCTAssertTrue(model.awaitingEndConfirmation)
            XCTAssertFalse(model.canApprove)
            XCTAssertEqual(model.stage, .idle)
            XCTAssertTrue(f.owners.allSatisfy(\.isRevoked))
            let saved = try XCTUnwrap(f.defaults.data(forKey: "SecureCom.lastLocalCallEnd"))
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: saved)["callID"], rendered)
            model.endCall(rendered)
            try await until { f.waiting[.hangup] != nil }
            XCTAssertEqual(f.ends, [rendered])
            XCTAssertEqual(f.hits[.create, default: 0], point == .state || point == .directory ? 0 : 1)
            if point == .create { XCTAssertEqual(model.stop, .stopping) }
            f.release(point)
            try await until { model.stop == nil }
            XCTAssertEqual(f.hits[.close, default: 0], f.owners.count)
            XCTAssertTrue(f.owners.allSatisfy(\.isRevoked))
            f.release(.hangup)
            try await until { model.state.ended }
            XCTAssertEqual(f.hits[.signing], signs, point.rawValue)
            XCTAssertEqual(f.hits[.approve], posts, point.rawValue)
            XCTAssertEqual(f.hits[.start], starts, point.rawValue)
            XCTAssertFalse(model.awaitingEndConfirmation)
        }
    }

    func testLostApprovalAndRelayRepliesUseExactOriginalAndSingleConsumer() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        f.lostApproval = true
        f.missingRecord = 1
        f.lostPush = true
        f.lostPull = true
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted || model.state.ended }
        XCTAssertEqual(model.stage, .accepted)
        XCTAssertEqual(f.hits[.own], 2)
        XCTAssertEqual(f.hits[.prompt], 1)
        XCTAssertEqual(f.hits[.signing], 1)
        XCTAssertEqual(f.hits[.approve], 1)
        XCTAssertEqual(f.hits[.start], 1)
        XCTAssertEqual(f.hits[.wire], 1)
        XCTAssertEqual(f.pushes.map(\.sequence), [1, 1, 2, 3])
        XCTAssertEqual(f.pushes.first, f.pushes.dropFirst().first)
        XCTAssertEqual(Array(f.pulls.prefix(2)), [0, 0])
        for _ in 0..<3 {
            await model.refresh()
            model.approveIntent(f.id)
        }
        XCTAssertEqual(f.owners.count, 1)
        XCTAssertEqual(f.hits[.start], 1)
        XCTAssertEqual(CallPresentation(model: model, person: .john).heading, "Peer acceptance verified")
        model.endCall(f.id)
        try await until { model.state.ended && model.stop == nil }
    }

    func testOverlappingPullRetriesTheSameCursorAndFeedsTheOwnerOnce() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        f.lostPull = true
        f.pendingPulls = 2
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted || model.state.ended }
        XCTAssertEqual(model.stage, .accepted)
        XCTAssertEqual(Array(f.pulls.prefix(4)), [0, 0, 0, 0])
        XCTAssertEqual(f.hits[.wire], 1)
        XCTAssertEqual(f.hits[.approve], 1)
        XCTAssertEqual(f.owners.count, 1)
        model.endCall(f.id)
        try await until { model.state.ended && model.stop == nil }
    }

    func testEndCancelsPendingPullWithoutPermittingAnotherAttempt() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        f.pendingPulls = 6
        await model.refresh()
        model.approveIntent(f.id)
        try await until { f.pulls == [0] }
        model.endCall(f.id)
        try await until { model.state.ended && model.stop == nil }
        XCTAssertEqual(f.pulls, [0])
        XCTAssertNil(f.hits[.wire])
        XCTAssertTrue(f.owners.allSatisfy(\.isRevoked))
    }

    func testLeaseExpiryWhileWaitingToRetryStopsTheOldReader() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let timer = ManualLeaseClock()
        let model = f.model(clock: timer.clock)
        f.clockStart = timer.clock.now()
        f.pendingPulls = 6
        await model.refresh()
        model.approveIntent(f.id)
        try await until { f.pulls == [0] }
        XCTAssertEqual(model.state.audioDeadline, timer.clock.now() + .seconds(35))
        timer.advance(35_000)
        try await until { model.state.ended && model.stop == nil }
        XCTAssertEqual(f.pulls, [0])
        XCTAssertNil(f.hits[.wire])
        XCTAssertTrue(f.owners[0].isRevoked)
        XCTAssertEqual(f.ends, [f.id])
    }

    func testNoBilateralClaimWhileFinalPushOrPeerAcceptIsMissing() async throws {
        for missing in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            f.omitAccept = missing
            f.hold = [.push]
            await model.refresh()
            model.approveIntent(f.id)
            try await until { f.waiting[.push] != nil && f.hits[missing ? .poll : .wire] != nil }
            XCTAssertEqual(model.stage, .securing)
            f.release(.push)
            try await until { missing ? f.pushes.count == 2 : model.stage == .accepted }
            XCTAssertEqual(model.stage, missing ? .securing : .accepted)
            model.sceneChanged(.background)
            XCTAssertTrue(model.awaitingEndConfirmation)
            XCTAssertTrue(f.owners.allSatisfy(\.isRevoked))
            try await until { model.state.ended && model.stop == nil }
        }
    }

    func testMismatchedReceiptInvalidChallengeBadRecordsAndRelayGapAllEnd() async throws {
        for fault in 0...5 {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            switch fault {
            case 0: f.invalidChallenge = true
            case 1: f.lostApproval = true; f.wrongReceipt = true
            case 2: f.rejectVerification = true
            case 3: f.badRelay = true
            case 4: f.keyMissing = true
            default: f.wrongOrigin = true
            }
            model.approveIntent(f.id)
            try await until("fault \(fault)") { model.state.ended && model.stop == nil }
            XCTAssertEqual(model.stage, .idle)
            XCTAssertEqual(f.ends, [f.id])
            if fault != 3 { XCTAssertNil(f.hits[.start]) }
            XCTAssertNil(f.hits[.wire])
            if fault == 0 || fault >= 4 { XCTAssertNil(f.hits[.prompt]); XCTAssertNil(f.hits[.approve]) }
            if fault == 1 { XCTAssertEqual(f.hits[.approve], 1) }
            if fault == 5 { XCTAssertNotNil(f.veto) }
        }
    }

    func testCloseFailureRetainsOwnerWhileRemoteEndAndReplacementProceedSeparately() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        f.hold = [.close, .hangup]
        f.failClose = true
        let old = f.id
        model.endCall(old)
        try await until { f.waiting[.close] != nil && f.waiting[.hangup] != nil }
        XCTAssertTrue(f.owners[0].isRevoked)
        f.id = UUID().uuidString.lowercased()
        f.local = false
        await model.refresh()
        XCTAssertEqual(model.state.callID, f.id)
        model.endCall(old)
        f.release(.close)
        f.release(.hangup)
        try await until { model.stop == .retry }
        let blocked = CallPresentation(model: model, person: .john)
        XCTAssertEqual(blocked.heading, "Call shutdown unconfirmed")
        XCTAssertEqual(blocked.audioDescription, "Microphone off · Audio unavailable")
        model.approveIntent(f.id)
        XCTAssertFalse(model.canApprove)
        XCTAssertEqual(f.hits[.create], 1)
        XCTAssertEqual(f.ends, [old])
        XCTAssertEqual(model.state.callID, f.id)
        XCTAssertTrue(model.active)
        f.failClose = false
        model.retryStop()
        model.retryStop()
        try await until { model.stop == nil }
        XCTAssertEqual(f.hits[.close], 2)
        XCTAssertEqual(f.ends, [old])
        XCTAssertTrue(model.canApprove)
    }

    func testRelaunchReconcilesOnlyOriginalIDWhileOfflineAndNeverRestoresConsent() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        f.local = true
        f.failEnd = true
        let original = f.model()
        await original.refresh()
        XCTAssertTrue(original.orphaned)
        XCTAssertFalse(original.canApprove)
        XCTAssertEqual(CallPresentation(model: original, person: .john).heading, "This call cannot resume securely")
        original.endCall(f.id)
        try await until { !original.submittingEnd }
        let restored = f.model()
        XCTAssertTrue(restored.awaitingEndConfirmation)
        XCTAssertEqual(restored.state.callID, f.id)
        XCTAssertFalse(restored.canPair)
        restored.endCall(f.id)
        try await until { !restored.submittingEnd }
        XCTAssertTrue(restored.awaitingEndConfirmation)
        XCTAssertTrue(f.owners.isEmpty)
        f.failEnd = false
        await restored.refresh()
        try await until { restored.state.ended }
        XCTAssertEqual(f.ends, [f.id, f.id, f.id])
        XCTAssertNil(f.defaults.data(forKey: "SecureCom.lastLocalCallEnd"))
        XCTAssertFalse(restored.awaitingEndConfirmation)
    }
}
@MainActor
final class ManualLeaseClock {
    private var instant = ContinuousClock.now
    private var waits: [UUID: (ContinuousClock.Instant, AsyncStream<Void>.Continuation)] = [:]

    var clock: AudioLeaseClock {
        AudioLeaseClock(now: { self.instant }, sleepUntil: { deadline in
            guard deadline > self.instant else { return }
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            self.waits[id] = (deadline, continuation)
            defer { self.waits[id] = nil }
            for await _ in stream {}
            try Task.checkCancellation()
        })
    }

    func advance(_ milliseconds: Int, wake: Bool = true) {
        instant += .milliseconds(milliseconds)
        if wake {
            for (deadline, continuation) in waits.values where instant >= deadline { continuation.finish() }
        }
    }
}

extension CallLifecycleTests {
    func testPromptPausesForFreshForegroundAndBackgroundStopsBeforeSigning() async throws {
        for background in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            f.hold = [.prompt]
            model.approveIntent(f.id)
            try await until { f.waiting[.prompt] != nil }
            model.sceneChanged(.inactive)
            if background { model.sceneChanged(.background) }
            f.release(.prompt)
            model.sceneChanged(.active)
            XCTAssertNil(f.hits[.signing])
            if background {
                XCTAssertTrue(f.owners[0].isRevoked)
                try await until { model.state.ended }
                XCTAssertNil(f.hits[.signing])
                XCTAssertNil(f.hits[.approve])
            } else {
                f.hold = [.state]
                let reading = Task { await model.refresh() }
                try await until { f.waiting[.state] != nil }
                XCTAssertNil(f.hits[.signing])
                f.release(.state)
                await reading.value
                try await until { model.stage == .accepted }
                XCTAssertEqual(f.hits[.signing], 1)
                model.endCall(f.id)
                try await until { model.state.ended }
            }
        }
    }

    func testOldAttemptReadCannotSatisfyANewForegroundCheck() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        f.hold = [.state, .directory]
        model.approveIntent(f.id)
        try await until { f.waiting[.state] != nil }
        model.sceneChanged(.inactive)
        model.sceneChanged(.active)
        XCTAssertFalse(model.hasCurrentState)

        f.release(.state)
        try await until { f.waiting[.directory] != nil }
        XCTAssertFalse(model.hasCurrentState, "The state request started before the new activation")
        f.release(.directory)
        f.hold = [.directory]
        let fresh = Task { await model.refresh() }
        try await until { f.waiting[.directory] != nil }
        XCTAssertFalse(model.hasCurrentState, "The new poll has not checked the peer yet")
        XCTAssertNil(f.hits[.signing])
        f.release(.directory)
        await fresh.value
        try await until { model.stage == .accepted }
        XCTAssertTrue(model.hasCurrentState)
        XCTAssertEqual(f.hits[.signing], 1)
        model.endCall(f.id)
        try await until { model.state.ended && model.stop == nil }
    }

    func testForegroundDoesNotRestorePeerAcceptanceBeforeCheckingTheDirectory() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        model.sceneChanged(.inactive)
        model.sceneChanged(.active)
        f.hold = [.directory]
        let fresh = Task { await model.refresh() }
        try await until { f.waiting[.directory] != nil }
        let presentation = CallPresentation(model: model, person: .john)
        XCTAssertFalse(model.hasCurrentState)
        XCTAssertEqual(presentation.room, "Unconfirmed")
        XCTAssertNotEqual(presentation.heading, "Peer acceptance verified")
        f.release(.directory)
        await fresh.value
        XCTAssertEqual(presentation.heading, "Peer acceptance verified")

        // The same rule applies when connectivity returns without a
        // scene transition. The first successful state alone is insufficient.
        f.rejectRequest = .response(503)
        await model.refresh()
        f.rejectRequest = nil
        f.hold = [.directory]
        let reconnect = Task { await model.refresh() }
        try await until { f.waiting[.directory] != nil }
        XCTAssertFalse(model.hasCurrentState)
        XCTAssertEqual(presentation.room, "Unconfirmed")
        f.release(.directory)
        await reconnect.value
        XCTAssertEqual(presentation.heading, "Peer acceptance verified")
        XCTAssertEqual(f.hits[.start], 1)
        model.endCall(f.id)
        try await until { model.state.ended && model.stop == nil }
    }

    func testCanceledPromptRequiresDeliberateNewApprovalAndFreshChallenge() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        f.refused = true
        model.approveIntent(f.id)
        try await until { model.canApprove }
        XCTAssertEqual(f.hits[.close], 1)
        XCTAssertTrue(f.ends.isEmpty)
        XCTAssertNil(f.hits[.signing])
        f.refused = false
        f.challenge = UUID().uuidString.lowercased()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        XCTAssertEqual(f.hits[.challenge], 2)
        XCTAssertEqual(f.hits[.prompt], 2)
        XCTAssertEqual(f.hits[.signing], 1)
        XCTAssertEqual(f.hits[.approve], 1)
        model.endCall(f.id)
        try await until { model.state.ended }
    }

    func testPairRevisionOrDescriptorChangeWhilePromptOpenNeverSigns() async throws {
        for change in 0...3 {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            f.hold = [.prompt]
            model.approveIntent(f.id)
            try await until { f.waiting[.prompt] != nil }
            switch change {
            case 0: try f.pair()
            case 1: f.wrongLocal = true
            case 2: f.descriptor2 = UUID().uuidString.lowercased()
            default: f.wrongOrigin = true
            }
            f.release(.prompt)
            try await until { model.state.ended }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertNil(f.hits[.signing])
            XCTAssertNil(f.hits[.approve])
        }
    }

    func testRemoteEndAndReplacementDiscardOldPollAndOldSigningCompletion() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        let old = f.id
        f.hold = [.signing]
        model.approveIntent(old)
        try await until { f.waiting[.signing] != nil }
        f.hold = [.state]
        let stale = Task { await model.refresh() }
        try await until { f.waiting[.state] != nil }
        f.ended = true
        await model.refresh()
        XCTAssertTrue(f.owners[0].isRevoked)
        try await until { model.stop == nil }
        f.ended = false
        f.id = UUID().uuidString.lowercased()
        await model.refresh()
        f.release(.signing)
        f.release(.state)
        await stale.value
        model.endCall(old)
        model.approveIntent(old)
        XCTAssertEqual(model.state.callID, f.id)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertTrue(model.canApprove)
        XCTAssertNil(f.hits[.approve])
        XCTAssertTrue(f.ends.isEmpty)
    }

    func testExpiredInvitationDuringApprovalCannotApproveAReplacement() async throws {
        for point in [AttemptFixture.Point.prompt, .signing] {
            let f = try AttemptFixture()
            defer { f.clean() }
            f.peer = false
            let model = f.model()
            await model.refresh()
            let old = f.id
            f.hold = [point]
            model.approveIntent(old)
            try await until { f.waiting[point] != nil }
            f.expiredInvitation = true
            f.ended = true
            await model.refresh()
            XCTAssertEqual(model.state.termination?.reason, .invitationExpired)
            XCTAssertFalse(model.canApprove)
            XCTAssertTrue(f.owners[0].isRevoked)
            try await until { model.stop == nil }
            f.expiredInvitation = false
            f.ended = false
            f.id = UUID().uuidString.lowercased()
            await model.refresh()
            f.release(point)
            model.approveIntent(old)
            await model.refresh()
            XCTAssertEqual(model.state.callID, f.id)
            XCTAssertEqual(model.stage, .idle)
            XCTAssertTrue(model.canApprove)
            XCTAssertNil(f.hits[.approve])
            if point == .prompt { XCTAssertNil(f.hits[.signing]) }
            XCTAssertTrue(f.ends.isEmpty)
        }
    }

    func testRequestStartBudgetNeverExtendsAndWakesIndependentlyOfNetwork() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let timer = ManualLeaseClock()
        let model = f.model(clock: timer.clock)
        let start = timer.clock.now()
        f.clockStart = start
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        let original = try XCTUnwrap(model.state.audioDeadline)
        XCTAssertEqual(original, start + .seconds(35))
        timer.advance(1200)
        f.clockStart = timer.clock.now()
        await model.refresh()
        XCTAssertEqual(model.state.audioDeadline, original)
        f.lease = 1000
        await model.refresh()
        XCTAssertEqual(model.state.audioDeadline, timer.clock.now() + .seconds(1))
        timer.advance(999)
        XCTAssertEqual(model.stage, .accepted)
        f.hold = [.state, .hangup]
        let hung = Task { await model.refresh() }
        try await until { f.waiting[.state] != nil }
        timer.advance(1)
        try await until { f.waiting[.hangup] != nil }
        XCTAssertTrue(f.owners[0].isRevoked)
        XCTAssertTrue(model.awaitingEndConfirmation)
        f.release(.state)
        await hung.value
        XCTAssertEqual(model.stage, .idle)
        f.release(.hangup)
        try await until { model.state.ended }
    }

    func testExpiredOnForegroundBeforeALateFreshLookingRead() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let manual = ManualLeaseClock()
        f.clockStart = manual.clock.now()
        let model = f.model(clock: manual.clock)
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        model.sceneChanged(.inactive)
        manual.advance(35_001, wake: false)
        model.sceneChanged(.active)
        XCTAssertTrue(f.owners[0].isRevoked)
        XCTAssertTrue(model.awaitingEndConfirmation)
        XCTAssertEqual(model.stage, .idle)
        try await until { model.state.ended }
    }

    func testBothLayoutsSuppressStaleApprovalAndRecheckBeforeRestoringAcceptance() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        let call = CallPresentation(model: model, person: .john)
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        XCTAssertEqual(call.heading, "Peer acceptance verified")
        XCTAssertEqual(call.room, "Both approved")
        XCTAssertEqual(call.approval(.john).optionalStatus, "Signature missing")

        func checkStale() {
            XCTAssertEqual(call.room, "Unconfirmed")
            XCTAssertNotEqual(call.heading, "Peer acceptance verified")
            XCTAssertFalse(model.canApprove)
            XCTAssertEqual(call.audioDescription, "Microphone off · Audio unavailable")
            for person in Person.allCases {
                let approval = call.approval(person)
                XCTAssertFalse(approval.verified)
                XCTAssertEqual(approval.status, "Unconfirmed")
                XCTAssertEqual(approval.optionalStatus, "Unconfirmed")
                XCTAssertEqual(approval.evidence, "Unconfirmed")
            }
        }
        model.sceneChanged(.inactive)
        checkStale()
        model.sceneChanged(.active)
        checkStale()
        f.rejectRequest = .response(503)
        await model.refresh()
        checkStale()
        f.rejectRequest = nil
        await model.refresh()
        XCTAssertTrue(call.approval(.john).verified)
        XCTAssertTrue(call.approval(.mark).verified)
        XCTAssertEqual(call.heading, "Peer acceptance verified")
        XCTAssertEqual(f.hits[.create], 1)
        XCTAssertEqual(f.hits[.start], 1)
        f.hold = [.hangup]
        model.endCall(f.id)
        checkStale()
        try await until { f.waiting[.hangup] != nil }
        f.release(.hangup)
        try await until { model.state.ended && model.stop == nil }
        XCTAssertEqual(call.room, "Locked")
    }

    func testSingleSlotCannotStartAndEarlierApprovalDeadlineStillApplies() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let manual = ManualLeaseClock()
        f.clockStart = manual.clock.now()
        f.peer = false
        let model = f.model(clock: manual.clock)
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .waiting }
        XCTAssertEqual(f.hits[.own], 1)
        XCTAssertNil(f.hits[.peer])
        XCTAssertNil(f.hits[.start])
        manual.advance(59_999)
        XCTAssertEqual(model.stage, .waiting)
        manual.advance(1)
        try await until { model.state.ended }
        XCTAssertNil(f.hits[.start])
    }
}
extension CallLifecycleTests {
    func testClosedRelayReconcilesRemoteEndWithoutSubmittingAnotherOne() async throws {
        for ended in [true, false] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            f.conflictAfterAccept = ended
            await model.refresh()
            model.approveIntent(f.id)
            try await until { model.state.ended && model.stop == nil }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertEqual(f.ends, ended ? [] : [f.id])
            XCTAssertFalse(model.awaitingEndConfirmation)
            if ended { XCTAssertNil(model.message) }
        }
    }

    func testChangingCallDoesNotHideDirectoryOrIdentityFailure() async throws {
        for local in [true, false] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            XCTAssertTrue(model.canApprove)
            f.id = UUID().uuidString.lowercased()
            if local { f.keyMissing = true }
            else { f.rejectDirectory = .response(503) }
            await model.refresh()
            XCTAssertEqual(model.state.callID, f.id)
            XCTAssertNotNil(model.connectionIssue)
            XCTAssertFalse(model.canApprove)
            model.approveIntent(f.id)
            XCTAssertEqual(model.stage, .idle)
            XCTAssertNil(f.hits[.create])
            f.keyMissing = false
            f.rejectDirectory = nil
            await model.refresh()
            XCTAssertTrue(model.canApprove)
        }
    }

    func testSupersededStateOrDirectoryFailureCannotDisplaceANewerRead() async throws {
        for point in [AttemptFixture.Point.state, .directory] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            f.hold = [point]
            if point == .state { f.rejectRequest = .response(401) }
            else { f.rejectDirectory = .response(503) }
            let slow = Task { await model.refresh() }
            try await until { f.waiting[point] != nil }
            f.rejectRequest = nil
            f.rejectDirectory = nil
            await model.refresh()
            XCTAssertTrue(model.canApprove)
            f.release(point)
            await slow.value
            XCTAssertNil(model.connectionIssue)
            XCTAssertTrue(model.canApprove)
            XCTAssertNil(f.veto)
        }
    }

    func testEndBypassesPendingStartAndWatchAndLateCompletionCannotReviveIt() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        f.idle = true
        f.peer = false
        let model = f.model()
        await model.refresh()
        XCTAssertTrue(model.canStart)
        f.hold = [.call, .watch, .hangup]
        let start = Task { await model.start() }
        try await until { f.waiting[.call] != nil }
        let activation = try XCTUnwrap(model.pollID)
        let observer = Task { await model.poll(activation) }
        defer { observer.cancel() }
        try await until { f.waiting[.watch] != nil }
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.active)
        await model.start()
        XCTAssertEqual(f.hits[.call], 1)
        model.endCall(f.id)
        XCTAssertTrue(model.awaitingEndConfirmation)
        try await until { f.waiting[.hangup] != nil }
        XCTAssertEqual(f.ends, [f.id])
        f.release(.hangup)
        try await until { model.state.ended }
        f.release(.call)
        await start.value
        observer.cancel()
        f.release(.watch)
        await observer.value
        XCTAssertTrue(model.state.ended)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.canStart)
        XCTAssertTrue(f.owners.isEmpty)
    }

    func testServiceExpiryIsNeverRestoredAsALocalEndRequest() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        for reason in ["invitationExpired", "approvalExpired", "reconnectExpired"] {
            let saved = try JSONEncoder().encode(["callID": f.id, "action": reason])
            f.defaults.set(saved, forKey: "SecureCom.lastLocalCallEnd")
            let model = f.model()
            XCTAssertFalse(model.awaitingEndConfirmation)
            await model.refresh()
            XCTAssertTrue(model.canApprove)
            XCTAssertTrue(f.ends.isEmpty)
        }
    }

    func testStartupPollRestoresExactLegacyActionEvenWhenServiceIsOffline() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let key = "SecureCom.lastLocalCallEnd"
        let original = try JSONEncoder().encode(["callID": f.id, "action": "hungUp"])
        f.defaults.set(original, forKey: key)
        f.failEnd = true
        f.rejectRequest = .response(503)
        f.hold = [.state, .hangup]
        let model = f.model()
        let activation = try XCTUnwrap(model.pollID)
        let task = Task { await model.poll(activation) }
        try await until { f.waiting[.state] != nil }
        XCTAssertTrue(f.ends.isEmpty)
        f.release(.state)
        try await until { f.waiting[.hangup] != nil }
        XCTAssertEqual(f.ends, [f.id])
        XCTAssertEqual(f.actions, [.hangup])
        XCTAssertTrue(model.awaitingEndConfirmation)
        model.approveIntent(f.id)
        XCTAssertFalse(model.canApprove)
        XCTAssertTrue(f.owners.isEmpty)
        task.cancel()
        f.release(.hangup)
        await task.value
        try await until { !model.submittingEnd }
        XCTAssertEqual(f.defaults.data(forKey: key), original)
        f.failEnd = false
        f.rejectRequest = nil
        await model.refresh()
        try await until { model.state.ended }
        XCTAssertEqual(f.actions, [.hangup, .hangup])
        XCTAssertEqual(f.ends, [f.id, f.id])
        XCTAssertNil(f.defaults.data(forKey: key))
    }

    func testRelaunchChecksSavedEndBeforeAutomaticRetry() async throws {
        for state in ["idle", "ended", "different"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let saved = f.id
            let key = "SecureCom.lastLocalCallEnd"
            f.defaults.set(try JSONEncoder().encode(["callID": saved, "action": "canceled"]), forKey: key)
            f.hold = [.state, .watch]
            switch state {
            case "idle": f.idle = true
            case "ended": f.ended = true
            default: f.id = UUID().uuidString.lowercased()
            }
            let model = f.model()
            let id = try XCTUnwrap(model.pollID)
            let task = Task { await model.poll(id) }
            defer { task.cancel() }
            try await until { f.waiting[.state] != nil }
            XCTAssertFalse(model.canApprove)
            XCTAssertFalse(model.canStart)
            XCTAssertTrue(f.ends.isEmpty)
            XCTAssertNil(f.hits[.hangup])
            f.release(.state)
            try await until { f.waiting[.watch] != nil }
            XCTAssertFalse(model.awaitingEndConfirmation)
            XCTAssertNil(f.defaults.data(forKey: key))
            XCTAssertTrue(f.ends.isEmpty)
            XCTAssertEqual(model.state.callID, f.idle ? nil : f.id)
            XCTAssertEqual(model.canApprove, state == "different")
            model.endCall(saved)
            XCTAssertFalse(model.submittingEnd)
            task.cancel()
            f.release(.watch)
            await task.value
        }
    }

    func testPendingEndAloneBlocksAnOtherwiseEligibleApproval() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        XCTAssertTrue(model.canApprove)
        f.hold = [.hangup]
        let original = model.state.callID
        model.endCall(f.id)
        try await until { f.waiting[.hangup] != nil }
        XCTAssertTrue(model.awaitingEndConfirmation)
        XCTAssertEqual(model.state.callID, original)
        XCTAssertTrue(model.hasCurrentState && model.active && model.peerVerified)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertNil(model.stop)
        XCTAssertFalse(model.busy || model.localApprovalVerified || model.canApprove)
        model.approveIntent(f.id)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertNil(f.hits[.create])
        f.release(.hangup)
        try await until { model.state.ended && !model.awaitingEndConfirmation }
    }

    func testAcceptedPairChangeOrBackgroundRevokesEvenWithBlockedClose() async throws {
        for background in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            await model.refresh()
            model.approveIntent(f.id)
            try await until { model.stage == .accepted }
            f.hold = [.close, .hangup]
            if background {
                model.sceneChanged(.inactive)
                XCTAssertEqual(model.stage, .accepted)
                XCTAssertFalse(model.hasCurrentState)
                model.sceneChanged(.background)
            } else {
                try f.pair()
                await model.refresh()
            }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertTrue(model.awaitingEndConfirmation)
            XCTAssertEqual(model.stage, .idle)
            try await until { f.waiting[.close] != nil && f.waiting[.hangup] != nil }
            f.release(.hangup)
            try await until { model.state.ended }
            XCTAssertFalse(model.canStart)
            f.release(.close)
            try await until { model.stop == nil }
            XCTAssertEqual(f.hits[.approve], 1)
            XCTAssertEqual(f.hits[.close], 1)
        }
    }

    func testReconciliationRequiresTheExactSubmissionEvenWhenLocalSlotIsAccepted() async throws {
        for change in AttemptFixture.ChangedRecord.allCases {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            f.lostApproval = true
            f.replaced = change
            await model.refresh()
            model.approveIntent(f.id)
            try await until { model.state.ended && model.stop == nil }
            XCTAssertTrue(f.local)
            XCTAssertEqual(f.hits[.signing], 1)
            XCTAssertEqual(f.hits[.approve], 1)
            XCTAssertEqual(f.hits[.own], 1)
            XCTAssertNil(f.hits[.peer])
            XCTAssertNil(f.hits[.start])
            XCTAssertTrue(f.owners[0].isRevoked)
        }
    }

    func testCloseReleasesTheQuarantinedOwnerOnlyAfterSuccess() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = f.model()
        await model.refresh()
        model.approveIntent(f.id)
        try await until { model.stage == .accepted }
        let liveOwner = { [weak owner = f.owners.first] in owner }
        f.owners.removeAll()
        f.failClose = true
        model.endCall(f.id)
        try await until { model.stop == .retry && model.state.ended }
        XCTAssertEqual(liveOwner()?.isRevoked, true)
        f.failClose = false
        model.retryStop()
        try await until { model.stop == nil && liveOwner() == nil }
        XCTAssertEqual(f.hits[.close], 2)
    }

    #if DEBUG
    func testUnconfirmedAuthorityIsNeverReportedAsDenialAndNoSensitiveInputsEscape() async throws {
        let prior = Diagnostics.current
        defer { Diagnostics.current = prior }
        for denied in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = f.model()
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            let log = try XCTUnwrap(Diagnostics(run: String(repeating: "d", count: 32), source: "A",
                                                directory: directory, capacity: 128))
            Diagnostics.current = log
            defer { try? FileManager.default.removeItem(at: directory) }
            if denied { f.rejectApproval = .response(403) }
            else { f.lostApproval = true; f.wrongReceipt = true }
            await model.refresh()
            model.approveIntent(f.id)
            try await until { model.state.ended && model.stop == nil }
            log.stop()
            await log.drain()
            let raw = try Data(contentsOf: directory.appending(path: "A-\(log.epoch).ndjson"))
            for value in [f.id, f.challenge, f.account.session, f.installation, f.account.server.absoluteString,
                          f.signature.base64EncodedString(), f.publicKey.base64EncodedString(),
                          f.other.base64EncodedString(), "SecureCom approval v3"] {
                XCTAssertNil(raw.range(of: Data(value.utf8)))
            }
            let events = try raw.split(separator: 10).map { try JSONDecoder().decode(RunEvent.self, from: Data($0)) }
            XCTAssertTrue(events.allSatisfy(\.valid))
            XCTAssertEqual(events.filter { $0.kind == .authorityResult }.compactMap(\.reason),
                           [denied ? .denied : .unknown])
            XCTAssertFalse(events.contains { $0.kind == .bilateralAccept })
            XCTAssertEqual(log.drops, 0)
        }
    }
    #endif
}
#endif
