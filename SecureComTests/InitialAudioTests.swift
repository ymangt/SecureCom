#if targetEnvironment(simulator)
import SwiftUI
import XCTest
@testable import SecureCom

@MainActor
final class InitialAudioTests: XCTestCase {
    private func until(_ name: String, file: StaticString = #filePath, line: UInt = #line,
                       _ predicate: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(4)
        while !predicate() {
            guard ContinuousClock.now < limit else {
                XCTFail("Missing \(name)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func accepted(_ f: AttemptFixture, granted: Bool = true, clock: AudioLeaseClock? = nil) async throws -> CallModel {
        f.audio.enabled = true
        f.audio.granted = granted
        let model = f.model(clock: clock)
        await model.refresh()
        model.joinAudio(f.id)
        model.approveIntent(f.id)
        model.joinAudio(f.id)
        try await until("accepted") { model.stage == .accepted }
        XCTAssertEqual(model.audioPhase, .off)
        XCTAssertNil(model.audioProgress.latest)
        XCTAssertTrue(f.audio.visits.isEmpty)
        XCTAssertTrue(f.audio.tokenRequests.isEmpty)
        XCTAssertEqual(f.owners.count, 1)
        return model
    }

    private func stopped(_ model: CallModel, _ f: AttemptFixture) async throws {
        try await until("retired") { model.stop == nil && model.stage == .idle && model.state.ended }
        XCTAssertTrue(f.owners.allSatisfy(\.isRevoked))
        XCTAssertNil(model.audioProgress.latest)
        XCTAssertEqual(model.audioPhase, .off)
        XCTAssertEqual(f.owners.count, 1)
        XCTAssertEqual(f.hits[.signing], 1)
        XCTAssertEqual(f.hits[.start], 1)
        XCTAssertEqual(f.ends, [f.id])
        XCTAssertLessThanOrEqual(f.audio.tokenRequests.count, 1)
        XCTAssertLessThanOrEqual(f.audio.watchCount, 1)
    }

    func testOneAcceptedOwnerThreeFreshGrantsAndNoCaptureBeforeBothReceipts() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        let a = f.audio
        a.hold = [.token, .probes, .receiptAck, .release, .progress]
        model.joinAudio(UUID().uuidString)
        XCTAssertEqual(model.audioPhase, .off)
        for _ in 0..<4 { model.joinAudio(f.id) }
        try await until("token") { a.waiting[.token] != nil }
        XCTAssertEqual(a.tokenRequests.count, 1)
        XCTAssertFalse(a.began)
        a.resume(.token)
        try await until("bound probes") { a.waiting[.probes] != nil }
        XCTAssertEqual(a.decisions.map(\.decision), [.begin])
        XCTAssertEqual(model.audioProgress.latest?.capture, false)
        XCTAssertNil(model.audioProgress.confirmed)
        XCTAssertFalse(model.audioProgress.hasDuplexProgress)
        a.lease = 12_000
        a.resume(.probes)
        try await until("unacknowledged receipt") { a.waiting[.receiptAck] != nil }
        XCTAssertEqual(a.decisions.map(\.decision), [.begin, .activate])
        XCTAssertEqual(model.audioProgress.confirmed?.probes, 3)
        XCTAssertEqual(model.audioProgress.confirmed?.systemInput, false)
        XCTAssertEqual(model.audioPhase, .joining)
        XCTAssertEqual(a.reads, 2)
        a.lease = 35_000
        a.resume(.receiptAck)
        try await until("release") { a.waiting[.release] != nil }
        XCTAssertEqual(model.audioPhase, .starting)
        XCTAssertNil(model.audioPhase.microphoneOn)
        XCTAssertEqual(CallPresentation(model: model, person: .john).audioDescription, "Starting microphone…")
        XCTAssertEqual(a.decisions.map(\.decision), [.begin, .activate, .release])
        XCTAssertEqual(a.reads, 3)
        XCTAssertTrue(a.decisions.allSatisfy { $0.callID == f.id && $0.session == a.session && $0.slot == 1 &&
            $0.foreground && $0.intent && $0.permission && $0.presence })
        let deadlines = a.decisions.map(\.deadline)
        XCTAssertLessThan(deadlines[1], deadlines[0])
        XCTAssertEqual(deadlines[2], deadlines[1])
        XCTAssertEqual(f.pushes.map(\.sequence), [1, 2, 3, 4])
        a.resume(.release)
        try await until("before real delivery") { a.waiting[.progress] != nil }
        XCTAssertEqual(model.audioPhase, .running)
        XCTAssertEqual(model.endAction, .canceled)
        XCTAssertEqual(model.audioPhase.microphoneOn, true)
        XCTAssertEqual(CallPresentation(model: model, person: .john).audioDescription, "Microphone on · Checking audio")
        XCTAssertEqual(model.audioProgress.latest?.systemInput, true)
        XCTAssertFalse(model.audioProgress.hasDuplexProgress)
        XCTAssertEqual(a.reads, 3)
        XCTAssertTrue(a.checks.isEmpty)
        a.resume(.progress)
        try await until("duplex") { model.audioProgress.hasDuplexProgress }
        XCTAssertEqual(model.endAction, .hungUp)
        XCTAssertEqual(a.watchCount, 1)
        XCTAssertEqual(a.tokenRequests.count, 1)
        // The 12 s setup grant above makes the first check-in due now.
        try await until("first monitored check-in") { a.decisions.count == 4 }
        XCTAssertEqual(a.checks, [true])
        XCTAssertEqual(a.reads, 4)
        XCTAssertEqual(a.decisions.last?.decision, .renew)
        XCTAssertEqual(a.decisions.last?.revision, 4)
        model.endCall(f.id)
        XCTAssertTrue(f.owners[0].isRevoked)
        try await stopped(model, f)
        try await until("presence cancellation") { a.watchClosed }
    }

    func testPermissionNeverGrantsIntentAndLatePromptCannotRestart() async throws {
        for end in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f, granted: false)
            model.joinAudio(f.id)
            XCTAssertEqual(model.audioPhase, .off)
            XCTAssertTrue(model.message?.contains("Settings") == true)
            await model.requestMicrophoneAccess(f.id)
            XCTAssertEqual(f.audio.visits, [.permission])
            XCTAssertTrue(f.audio.tokenRequests.isEmpty)
            f.audio.allow = true
            f.audio.hold = [.permission]
            let prompt = Task { await model.requestMicrophoneAccess(f.id) }
            try await until("permission prompt") { f.audio.waiting[.permission] != nil }
            model.joinAudio(f.id)
            model.sceneChanged(.inactive)
            if end { model.endCall(f.id) }
            f.audio.resume(.permission)
            await prompt.value
            XCTAssertEqual(model.audioPhase, .off)
            XCTAssertTrue(f.audio.tokenRequests.isEmpty)
            model.sceneChanged(.active)
            model.joinAudio(f.id)
            XCTAssertEqual(model.audioPhase, .off)
            if !end {
                await model.refresh()
                XCTAssertTrue(f.audio.tokenRequests.isEmpty)
                model.joinAudio(f.id)
                try await until("explicit join") { model.audioProgress.hasDuplexProgress }
                model.endCall(f.id)
            }
            try await stopped(model, f)
        }
    }

    func testEndInterruptsEachMediaWaitAndRejectsLateCompletion() async throws {
        for point in InitialAudioFixture.Point.setup {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f)
            f.audio.hold = [point]
            model.joinAudio(f.id)
            try await until(point.rawValue) { f.audio.waiting[point] != nil }
            let issued = f.audio.decisions.count
            model.endCall(f.id)
            XCTAssertTrue(f.owners[0].isRevoked, point.rawValue)
            XCTAssertEqual(model.stage, .idle)
            f.audio.resume(point)
            model.joinAudio(f.id)
            try await stopped(model, f)
            XCTAssertEqual(f.audio.decisions.count, issued, point.rawValue)
        }
    }

    func testBadTokenPresenceAndNativeOutcomesEndWithoutFallbackOrRetry() async throws {
        for fault in InitialAudioFixture.Fault.allCases {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f)
            f.audio.fault = fault
            model.joinAudio(f.id)
            try await stopped(model, f)
            XCTAssertEqual(f.audio.tokenRequests.count, 1)
            switch fault {
            case .lostToken, .origin, .request, .room, .participant, .recovery, .crossedSession, .sessionRevoked:
                XCTAssertTrue(f.audio.decisions.isEmpty)
            case .failedStart, .senderReplaced, .manualInput, .wrongGeneration:
                XCTAssertEqual(f.audio.decisions.last?.decision, .release)
            default: XCTAssertFalse(f.audio.decisions.contains { $0.decision == .release })
            }
        }
    }

    func testPresenceNeedsPositiveReadAfterWakeAndImmediateRevocationOnSocketLoss() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        let a = f.audio
        a.ready = false
        a.hold = [.activate]
        model.joinAudio(f.id)
        try await until("listening") { a.watchCount == 1 && a.reads == 1 }
        XCTAssertTrue(a.decisions.isEmpty)
        // A regular refresh of the same service version grants nothing.
        await model.refresh()
        XCTAssertTrue(a.decisions.isEmpty)
        a.ready = true
        a.version = UUID().uuidString.lowercased()
        await model.refresh()
        try await until("suspended activation") { a.waiting[.activate] != nil }
        XCTAssertEqual(a.reads, 3)
        a.watchEnd?.finish()
        try await until("interrupt before SDK completion") { f.owners[0].isRevoked }
        a.resume(.activate)
        try await stopped(model, f)
        XCTAssertEqual(a.decisions.map(\.decision), [.begin, .activate])
    }

    func testCurrentPermissionForegroundAndLeaseAreRequiredThroughStart() async throws {
        enum Loss: CaseIterable { case permission, inactive, background, expiry, timer, delayedRead, replacement }
        let reads: Set<InitialAudioFixture.Point> = [.beginRead, .activateRead, .releaseRead]
        for point in InitialAudioFixture.Point.setup {
            for loss in Loss.allCases {
                if loss == .delayedRead && !reads.contains(point) { continue }
                let f = try AttemptFixture()
                defer { f.clean() }
                let clock = ManualLeaseClock()
                f.clockStart = clock.clock.now()
                let model = try await accepted(f, clock: clock.clock)
                f.audio.hold = [point]
                model.joinAudio(f.id)
                try await until(point.rawValue) { f.audio.waiting[point] != nil }
                let count = f.audio.decisions.count
                switch loss {
                case .permission: f.audio.granted = false
                case .inactive: model.sceneChanged(.inactive)
                case .background: model.sceneChanged(.background)
                case .expiry: clock.advance(35_000, wake: false)
                case .timer:
                    // The independent lease timer must interrupt a suspended
                    // operation even if it never returns to perform a check.
                    clock.advance(35_000)
                    try await until("timer at " + point.rawValue) { f.owners[0].isRevoked }
                case .delayedRead: clock.advance(1_000, wake: false)
                case .replacement:
                    f.descriptor2 = UUID().uuidString.lowercased()
                    await model.refresh()
                }
                if [.inactive, .background, .replacement].contains(loss) { XCTAssertTrue(f.owners[0].isRevoked) }
                f.audio.resume(point)
                try await stopped(model, f)
                XCTAssertEqual(f.audio.decisions.count, count, "\(point) / \(loss)")
            }
        }
    }

    func testExpiryWhileWaitingForPeerPresenceNeverStartsTheEngine() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let clock = ManualLeaseClock()
        f.clockStart = clock.clock.now()
        let model = try await accepted(f, clock: clock.clock)
        f.audio.ready = false
        model.joinAudio(f.id)
        try await until("waiting for both phones") { f.audio.watchEnd != nil && f.audio.reads == 1 }
        XCTAssertTrue(f.audio.decisions.isEmpty)
        clock.advance(35_000)
        try await stopped(model, f)
        try await until("closed presence request") { f.audio.watchClosed }
        f.audio.ready = true
        f.audio.version = UUID().uuidString.lowercased()
        await model.refresh()
        model.joinAudio(f.id)
        XCTAssertTrue(f.audio.decisions.isEmpty)
        XCTAssertEqual(f.audio.tokenRequests.count, 1)
        XCTAssertEqual(model.audioPhase, .off)
    }

    func testBufferedTrackAndInterruptedJoinCannotLeaveAnOldCallEligible() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        let a = f.audio
        a.pendingTrack = true
        a.hold = [.releaseRead]
        model.joinAudio(f.id)
        try await until("activation after buffered track") { a.waiting[.releaseRead] != nil }
        XCTAssertFalse(a.pendingTrack)
        XCTAssertEqual(model.audioProgress.latest?.stage, .confirmed)
        f.failEnd = true
        model.endCall(f.id)
        XCTAssertTrue(f.owners[0].isRevoked)
        XCTAssertNil(model.audioProgress.confirmed)
        a.resume(.releaseRead)
        try await until("offline End") { model.stop == nil && !model.submittingEnd }
        XCTAssertTrue(model.awaitingEndConfirmation)
        let restored = f.model()
        for candidate in [model, restored] {
            candidate.joinAudio(f.id)
            await candidate.requestMicrophoneAccess(f.id)
            candidate.approveIntent(f.id)
            XCTAssertEqual(candidate.audioPhase, .off)
            XCTAssertTrue(candidate.awaitingEndConfirmation)
        }
        XCTAssertEqual(a.decisions.map(\.decision), [.begin, .activate])
        XCTAssertEqual(a.tokenRequests.count, 1)
        XCTAssertEqual(f.owners.count, 1)
        f.failEnd = false
        await restored.refresh()
        try await until("original end reconciled") { restored.state.ended && !restored.awaitingEndConfirmation }
        XCTAssertEqual(f.ends, [f.id, f.id])
        XCTAssertEqual(f.actions, [.cancel, .cancel])
    }

    func testOfflineEndAfterDuplexRestoresHangupWithoutRestoringAudio() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        model.joinAudio(f.id)
        try await until("duplex") { model.audioProgress.hasDuplexProgress }
        XCTAssertEqual(model.endAction, .hungUp)
        XCTAssertEqual(CallPresentation(model: model, person: .john).endTitle, "Hang Up")
        f.failEnd = true
        model.endCall(f.id)
        try await until("pending hangup") { model.awaitingEndConfirmation && !model.submittingEnd && model.stop == nil }
        XCTAssertTrue(f.owners[0].isRevoked)
        let restored = f.model()
        XCTAssertTrue(restored.awaitingEndConfirmation)
        XCTAssertEqual(restored.endAction, .hungUp)
        restored.joinAudio(f.id)
        XCTAssertEqual(restored.audioPhase, .off)
        f.failEnd = false
        await restored.refresh()
        try await until("original hangup confirmed") { restored.state.ended && !restored.awaitingEndConfirmation }
        XCTAssertEqual(f.ends, [f.id, f.id])
        XCTAssertEqual(f.actions, [.hangup, .hangup])
        XCTAssertEqual(f.audio.tokenRequests.count, 1)
        XCTAssertEqual(f.owners.count, 1)
    }

    func testLocalRetirementDoesNotClearPendingRoomOrParticipantCleanup() async throws {
        for remote in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f)
            model.joinAudio(f.id)
            try await until("duplex") { model.audioProgress.hasDuplexProgress }
            f.roomClosurePending = true
            f.participantRemovalPending = true
            if remote {
                f.ended = true
                await model.refresh()
            } else {
                model.endCall(f.id)
            }
            try await until("local stop and service acknowledgment") {
                model.state.ended && !model.awaitingEndConfirmation && model.stop == nil && model.audioPhase == .off
            }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertTrue(model.closureUnconfirmed)
            XCTAssertFalse(model.canStart)

            // Clear the two pending flags in opposite orders. Either one
            // alone must still block a new start and the old audio intent.
            f.roomClosurePending = remote
            f.participantRemovalPending = !remote
            await model.refresh()
            XCTAssertTrue(model.hasCurrentState)
            XCTAssertTrue(model.closureUnconfirmed)
            XCTAssertFalse(model.canPair)
            XCTAssertFalse(model.canStart)
            await model.start()
            model.joinAudio(f.id)
            XCTAssertEqual(model.audioPhase, .off)
            XCTAssertNil(f.hits[.call])
            XCTAssertNil(model.monitor)
            XCTAssertEqual(f.audio.tokenRequests.count, 1)
            XCTAssertEqual(f.owners.count, 1)
            XCTAssertEqual(f.ends.count, remote ? 0 : 1)

            f.roomClosurePending = false
            f.participantRemovalPending = false
            await model.refresh()
            XCTAssertFalse(model.closureUnconfirmed)
            XCTAssertTrue(model.canStart)
            XCTAssertEqual(model.audioPhase, .off)
        }
    }

    func testPendingEndAloneBlocksInputOnAnOtherwiseEligibleAttempt() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        let entry = model.audioEntry
        XCTAssertTrue(entry.permitsIntent)
        var blocked = entry
        blocked.ending = true
        XCTAssertFalse(blocked.permitsIntent)
        f.hold = [.hangup]
        model.endCall(f.id)
        try await until("saved End") { f.waiting[.hangup] != nil && model.stop == nil }
        XCTAssertTrue(model.audioEntry.ending)
        XCTAssertFalse(model.audioEntry.permitsIntent)
        model.joinAudio(f.id)
        XCTAssertEqual(model.audioPhase, .off)
        XCTAssertTrue(f.audio.tokenRequests.isEmpty)
        f.release(.hangup)
        try await stopped(model, f)
    }

    func testActiveInputIsRevokedEvenWithRemoteEndAndLateObservation() async throws {
        for remote in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f)
            f.audio.hold = [.progress]
            f.hold = [.close]
            model.joinAudio(f.id)
            try await until("started before receiver") { f.audio.waiting[.progress] != nil }
            if remote {
                f.ended = true
                await model.refresh()
            } else {
                model.sceneChanged(.background)
            }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertEqual(model.audioPhase, .retiring)
            XCTAssertFalse(model.audioProgress.hasDuplexProgress)
            f.audio.resume(.progress)
            try await until("quarantined") { f.waiting[.close] != nil }
            XCTAssertFalse(model.canStart)
            XCTAssertNil(model.audioProgress.latest)
            f.release(.close)
            try await until("drained") { model.stop == nil && model.state.ended }
            XCTAssertEqual(model.audioPhase, .off)
            XCTAssertEqual(f.ends.count, remote ? 0 : 1)
        }
    }

    func testProbesPacketsOrLocalSendAloneNeverEstablishDuplex() throws {
        func reading(_ phase: InitialAudioSample.Stage, send: UInt64, receive: UInt64,
                     insert: UInt64, playout: Bool) -> InitialAudioSample {
            .init(stage: phase, generation: 1, sealed: send, sent: send, probes: 5, received: receive,
                  inserted: insert, capture: phase == .released, systemInput: phase == .released, playout: playout)
        }
        let barrier = reading(.confirmed, send: 6, receive: 5, insert: 0, playout: false)
        for (send, receive, insert, play) in [(7, 5, 0, false), (6, 6, 1, true), (7, 6, 0, false), (7, 6, 1, false)] {
            var progress = InitialAudioProgress()
            try progress.record(barrier, decision: .activate)
            let partial = reading(.released, send: UInt64(send), receive: UInt64(receive),
                                  insert: UInt64(insert), playout: play)
            try progress.record(partial, decision: .release)
            XCTAssertFalse(progress.hasDuplexProgress)
            var observed = reading(.released, send: 7, receive: 7, insert: 2, playout: true)
            try progress.record(observed, decision: .release)
            XCTAssertFalse(progress.hasDuplexProgress)
            observed.duplexProgress = .init(at: .now, sent: 7, inserted: 2)
            try progress.record(observed, decision: .release)
            XCTAssertTrue(progress.hasDuplexProgress)
            XCTAssertThrowsError(try progress.record(partial, decision: .release))
        }
    }

    func testPresenceConflictDuringReleaseRevokesBeforeCheckingRemoteEnd() async throws {
        for ended in [true, false] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await accepted(f)
            f.audio.watchConflict = true
            f.audio.hold = [.release]
            model.joinAudio(f.id)
            try await until("release in flight") { f.audio.waiting[.release] != nil && f.audio.watchEnd != nil }
            f.hold = [.state]
            f.ended = ended
            f.audio.watchEnd?.finish()
            try await until("checking terminal state") { f.waiting[.state] != nil }
            XCTAssertTrue(f.owners[0].isRevoked)
            XCTAssertFalse(model.audioProgress.hasDuplexProgress)
            XCTAssertTrue(f.ends.isEmpty)
            f.audio.resume(.release)
            f.release(.state)
            try await until("reconciled") { model.state.ended && model.stop == nil && !model.awaitingEndConfirmation }
            XCTAssertEqual(f.ends, ended ? [] : [f.id])
            XCTAssertNil(model.message)
            XCTAssertEqual(model.audioPhase, .off)
            XCTAssertEqual(f.audio.tokenRequests.count, 1)
        }
    }

    #if DEBUG
    func testAudioLoggingRedactsCredentialsAndWaitsForConfirmedStop() async throws {
        let prior = Diagnostics.current
        defer { Diagnostics.current = prior }
        let f = try AttemptFixture()
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            f.clean()
            try? FileManager.default.removeItem(at: folder)
        }
        f.audio.enabled = true
        f.audio.granted = true
        f.audio.hold = [.release]
        let model = f.model()
        let log = try XCTUnwrap(Diagnostics(run: String(repeating: "d", count: 32), source: "A",
                                            directory: folder, capacity: 128))
        Diagnostics.current = log
        await model.refresh()
        model.approveIntent(f.id)
        try await until("accepted") { model.stage == .accepted }
        model.recordAudioRender()
        model.joinAudio(f.id)
        try await until("starting") { f.audio.waiting[.release] != nil }
        model.recordAudioRender()
        f.audio.resume(.release)
        try await until("input and output") { model.audioProgress.hasDuplexProgress }
        model.recordAudioRender()
        f.failClose = true
        model.endCall(f.id)
        try await until("unconfirmed stop") { model.stop == .retry }
        model.recordAudioRender()
        f.failClose = false
        model.retryStop()
        try await stopped(model, f)
        model.recordAudioRender()
        log.stop()
        await log.drain()
        let bytes = try Data(contentsOf: folder.appending(path: "A-\(log.epoch).ndjson"))
        let secrets = [f.id, f.descriptor1, f.descriptor2, f.account.session, f.challenge, f.installation,
                       f.signature.base64EncodedString(), f.publicKey.base64EncodedString(),
                       f.other.base64EncodedString(), f.audio.session, f.audio.credential] + f.audio.tokenRequests
        for secret in secrets { XCTAssertNil(bytes.range(of: Data(secret.utf8))) }
        let rows = try bytes.split(separator: 10).map { try JSONDecoder().decode(RunEvent.self, from: Data($0)) }
        XCTAssertEqual(log.drops, 0)
        XCTAssertTrue(rows.allSatisfy(\.valid))
        XCTAssertFalse(rows.contains { $0.live == true })
        let renders = rows.filter { $0.kind == .render }
        XCTAssertEqual(renders.map(\.mic), [false, nil, true, nil, false])
        let on = try XCTUnwrap(renders.first { $0.mic == true })
        let pending = try XCTUnwrap(renders.last { $0.mic == nil })
        let after = rows.filter { $0.kind == .audioOff && $0.seq > on.seq }
        XCTAssertEqual(after.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(after.first).seq, pending.seq)
    }
    #endif

    func testUnconfirmedShutdownBlocksReuseUntilRetry() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let model = try await accepted(f)
        model.joinAudio(f.id)
        try await until("released") { model.audioProgress.hasDuplexProgress }
        f.failClose = true
        model.endCall(f.id)
        XCTAssertTrue(f.owners[0].isRevoked)
        try await until("quarantine") { model.stop == .retry }
        XCTAssertNil(model.audioPhase.microphoneOn)
        XCTAssertEqual(CallPresentation(model: model, person: .john).audioDescription, "Microphone stop unconfirmed")
        XCTAssertFalse(model.canStart)
        XCTAssertFalse(model.canApprove)
        model.joinAudio(f.id)
        f.failClose = false
        model.retryStop()
        try await stopped(model, f)
        XCTAssertEqual(f.hits[.close], 2)
    }
}
#endif
