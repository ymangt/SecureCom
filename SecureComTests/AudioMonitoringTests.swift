#if targetEnvironment(simulator)
import SwiftUI
import XCTest
@testable import SecureCom

@MainActor
final class AudioMonitoringTests: XCTestCase {
    private func until(_ label: String, file: StaticString = #filePath, line: UInt = #line,
                       _ predicate: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < limit else {
                XCTFail("Missing " + label, file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func running(_ f: AttemptFixture, clock: ManualLeaseClock? = nil,
                         lease: Int = 35_000) async throws -> CallModel {
        f.clockStart = clock?.clock.now()
        f.audio.enabled = true
        f.audio.granted = true
        f.audio.lease = lease
        let model = f.model(clock: clock?.clock)
        await model.refresh()
        model.approveIntent(f.id)
        try await until("peer ACCEPT") { model.stage == .accepted }
        model.joinAudio(f.id)
        try await until("monitored") { model.audioProgress.hasDuplexProgress }
        return model
    }

    private func advance(_ clock: ManualLeaseClock, _ f: AttemptFixture, _ ms: Int) async throws {
        let before = f.audio.advances
        clock.advance(ms)
        f.clockStart = clock.clock.now()
        try await until("next sample") { f.audio.advances > before }
    }

    private func closed(_ model: CallModel, _ f: AttemptFixture) async throws {
        try await until("retirement") { model.stage == .idle && model.audioPhase == .off && model.stop == nil }
        XCTAssertFalse(model.audioReadyForPresentation)
        XCTAssertNil(model.monitor)
        XCTAssertEqual(f.owners.count, 1)
        XCTAssertTrue(f.owners[0].isRevoked)
        XCTAssertEqual(f.hits[.start], 1)
        XCTAssertEqual(f.audio.tokenRequests.count, 1)
    }

    func testStallAndEarlierLeaseCheckedBeforeAcceptingProgress() throws {
        let start = ContinuousClock.now
        for established in [false, true] {
            for earlier in [false, true] {
                for offset in [-1, 0, 1] {
                    let deadline = start + .seconds(earlier ? 1 : 35)
                    var monitor = AudioMonitor(start: start, deadline: deadline)
                    func sample(_ count: UInt64, _ at: ContinuousClock.Instant) -> InitialAudioSample {
                        .init(stage: .released, generation: 1, sealed: count, sent: count, probes: 2,
                              received: count, inserted: count - 2, capture: true, systemInput: true,
                              playout: true, duplexProgress: .init(at: at, sent: count, inserted: count - 2))
                    }
                    if established { try monitor.observe(sample(3, start), now: start) }
                    let cutoff = start + .seconds(earlier ? 1 : established ? 2 : 4)
                    let now = cutoff + .milliseconds(offset)
                    if offset < 0 {
                        try monitor.observe(sample(4, now), now: now)
                        XCTAssertTrue(monitor.recent(now))
                        XCTAssertNoThrow(try monitor.next(now: now, deadline: deadline))
                    } else {
                        XCTAssertThrowsError(try monitor.next(now: now, deadline: deadline))
                        if !earlier { XCTAssertThrowsError(try monitor.observe(sample(4, now), now: now)) }
                    }
                }
            }
        }
    }

    func testFrozenDirectionsReplaysAndDifferentGenerationsCannotRenew() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(13)
        let due = start + .seconds(1)
        func frame(_ g: UInt32, _ sent: UInt64, _ inserted: UInt64,
                   _ time: ContinuousClock.Instant) -> InitialAudioSample {
            .init(stage: .released, generation: g, sealed: sent, sent: sent, probes: 3,
                  received: inserted + 3, inserted: inserted, capture: true, systemInput: true,
                  playout: true, duplexProgress: .init(at: time, sent: sent, inserted: inserted))
        }
        var m = AudioMonitor(start: start, deadline: end)
        try m.observe(frame(1, 4, 1, start), now: start)
        // Live totals can advance while the last proven sample stays frozen.
        var pending = frame(1, 5, 2, start)
        XCTAssertThrowsError(try m.observe(pending, now: due))
        pending.duplexProgress = .init(at: start, sent: 4, inserted: 1)
        try m.observe(pending, now: due)
        XCTAssertNil(try m.next(now: due, deadline: end))
        for invalid in [frame(2, 5, 2, due), frame(1, 4, 2, due), frame(1, 5, 1, due),
                        frame(1, 5, 2, due + .milliseconds(1))] {
            XCTAssertThrowsError(try m.observe(invalid, now: due))
        }
        try m.observe(frame(1, 5, 2, due), now: due)
        let check = try XCTUnwrap(m.next(now: due, deadline: end))
        XCTAssertTrue(check.renew)
        XCTAssertNil(try m.next(now: due, deadline: end))
        m.invalidate(until: due)
        XCTAssertFalse(try m.consume(check, now: due))
        XCTAssertThrowsError(try m.consume(check, now: due))
        let refresh = try XCTUnwrap(m.next(now: due, deadline: end))
        XCTAssertFalse(refresh.renew)
    }

    func testFrozenProofCountsAcrossAnInFlightPacketAndReceiptReplay() throws {
        let start = ContinuousClock.now
        var monitor = AudioMonitor(start: start, deadline: start + .seconds(35))
        let next = start + .milliseconds(120)
        // An extra frame was delivered during the first statistics read.
        // The second read confirms it with identical live totals.
        var sample = InitialAudioSample(stage: .released, generation: 1, sealed: 11, sent: 11,
            probes: 3, received: 11, inserted: 8, capture: true, systemInput: true, playout: true,
            duplexProgress: .init(at: start, sent: 10, inserted: 7))
        try monitor.observe(sample, now: start)
        sample.duplexProgress = .init(at: start, sent: 11, inserted: 8)
        XCTAssertThrowsError(try monitor.observe(sample, now: next))
        sample.duplexProgress = .init(at: next, sent: 12, inserted: 9)
        XCTAssertThrowsError(try monitor.observe(sample, now: next))
        sample.duplexProgress = .init(at: next, sent: 11, inserted: 8)
        try monitor.observe(sample, now: next)
        try monitor.observe(sample, now: next + .milliseconds(200))
        XCTAssertEqual(monitor.stall, next + .seconds(2))
    }

    func testRetryFloorsAndFourAttemptLimitForActiveServiceOnly() throws {
        let start = ContinuousClock.now
        let end = start + .seconds(35)
        for status in [429, 500, 502, 503, 504] {
            for seconds in [nil, 0, 1, 10, UInt32.max] as [UInt32?] {
                let error = V3Error.response(status, retryAfterSeconds: seconds)
                for n in 0...4 {
                    let value = try XCTUnwrap(AudioMonitor.retryTime(error, attempt: n, now: start, deadline: end))
                    if n == 4 || seconds == UInt32.max { XCTAssertEqual(value, end); continue }
                    let floor = max(Duration.milliseconds(250 << n), .seconds(Int64(seconds ?? 0)))
                    XCTAssertGreaterThanOrEqual(value, start + floor)
                    XCTAssertLessThan(value, start + floor + .milliseconds(80))
                }
            }
        }
        for error in [V3Error.response(401), .response(403), .response(409), .response(501),
                      .invalid, .encoding, .relayPullPending, .destination] {
            XCTAssertNil(AudioMonitor.retryTime(error, attempt: 0, now: start, deadline: end))
        }
    }

    func testRestoringCurrentStateCannotReuseTheConfirmationSampleToRenew() throws {
        let t = ContinuousClock.now, deadline = t + .seconds(12)
        var monitor = AudioMonitor(start: t, deadline: deadline)
        func sample(_ n: UInt64, at time: ContinuousClock.Instant) -> InitialAudioSample {
            .init(stage: .released, generation: 1, sealed: n + 2, sent: n + 2, probes: 2,
                  received: n + 2, inserted: n, capture: true, systemInput: true, playout: true,
                  duplexProgress: .init(at: time, sent: n + 2, inserted: n))
        }
        try monitor.observe(sample(1, at: t), now: t)
        let lost = try XCTUnwrap(monitor.next(now: t, deadline: deadline))
        _ = try monitor.consume(lost, now: t)
        try monitor.retry(V3Error.response(503), now: t, deadline: deadline)
        let read = t + .milliseconds(350)
        try monitor.observe(sample(2, at: read), now: read)
        let check = try XCTUnwrap(monitor.next(now: read, deadline: deadline))
        XCTAssertFalse(check.renew)
        let restored = read + .milliseconds(50)
        XCTAssertTrue(try monitor.consume(check, now: restored))
        monitor.confirmed(check, now: restored, deadline: deadline)
        XCTAssertNil(try monitor.next(now: restored, deadline: deadline))
        try monitor.observe(sample(3, at: restored), now: restored)
        XCTAssertNil(try monitor.next(now: restored, deadline: deadline))
        let later = restored + .milliseconds(100)
        try monitor.observe(sample(4, at: later), now: later)
        XCTAssertEqual(try monitor.next(now: later, deadline: deadline)?.renew, true)
    }

    func testRotationsAndRenewalsCrossOriginalDeadlineWithoutReplacingOwner() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let clock = ManualLeaseClock()
        let model = try await running(f, clock: clock)
        let start = clock.clock.now()
        for t in 1...51 {
            try await advance(clock, f, 1_000)
            try await until("delivered sample \(t)") { model.audioProgress.latest?.duplexProgress?.at == clock.clock.now() }
            if t.isMultiple(of: 10) {
                try await until("renewal \(t)") { model.monitor?.renewals == UInt64(t / 10) }
                XCTAssertEqual(model.state.audioDeadline, clock.clock.now() + .seconds(35))
            }
            if t.isMultiple(of: 24) {
                f.audio.watchEnd?.finish()
                try await until("rotation \(t)") { f.audio.watchCount == t / 24 + 1 && !model.audioServiceStale }
            }
        }
        XCTAssertGreaterThan(try XCTUnwrap(model.state.audioDeadline), start + .seconds(80))
        XCTAssertEqual(f.audio.decisions.map(\.revision), Array(1...8))
        XCTAssertEqual(f.audio.checks.filter { !$0 }.count, 2)
        XCTAssertEqual(model.monitor?.rotations, 2)
        XCTAssertTrue(model.audioReadyForPresentation)
        XCTAssertEqual(model.endAction, .hungUp)
        model.endCall(f.id)
        try await closed(model, f)
    }

    func testTransientFailuresOnlyRecoverAfterCurrentScopedRead() async throws {
        for status in [429, 500, 502, 503, 504] {
            for hint in [nil, UInt32(1)] {
                let f = try AttemptFixture()
                defer { f.clean() }
                let clock = ManualLeaseClock()
                f.audio.hold = [.checkIn]
                f.audio.checkErrors = [V3Error.response(status, retryAfterSeconds: hint)]
                let model = try await running(f, clock: clock, lease: 12_000)
                try await until("check") { f.audio.waiting[.checkIn] != nil }
                let before = model.state.audioDeadline
                f.audio.resume(.checkIn)
                try await until("stale") { model.audioServiceStale }
                XCTAssertFalse(model.audioReadyForPresentation)
                XCTAssertFalse(model.hasCurrentState)
                XCTAssertFalse(model.audioEntry.permitsIntent)
                model.joinAudio(f.id)
                await model.refresh()
                XCTAssertTrue(model.audioServiceStale)
                XCTAssertEqual(model.audioPhase, .running)
                XCTAssertEqual(model.state.audioDeadline, before)
                XCTAssertEqual(f.audio.checks, [true])
                f.audio.hold = [.checkIn]
                try await advance(clock, f, hint == nil ? 249 : 999)
                XCTAssertEqual(f.audio.checks, [true])
                try await advance(clock, f, 100)
                try await until("read only") { f.audio.waiting[.checkIn] != nil }
                XCTAssertEqual(f.audio.checks, [true, false])
                XCTAssertFalse(model.audioReadyForPresentation)
                f.audio.lease = 35_000
                f.audio.resume(.checkIn)
                try await until("confirmed read") { model.audioReadyForPresentation }
                XCTAssertEqual(f.audio.checks, [true, false])
                try await advance(clock, f, 150)
                try await until("restored") { model.audioReadyForPresentation && model.monitor?.renewals == 1 }
                XCTAssertEqual(f.audio.checks, [true, false, true])
                XCTAssertEqual(f.audio.decisions.count, 4)
                model.endCall(f.id)
                try await closed(model, f)
            }
        }
    }

    func testDelayedConfirmationOrLostResponseCannotExtendOldLease() async throws {
        for lost in [false, true] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            f.audio.hold = [.checkIn]
            if lost { f.audio.checkErrors = [URLError(.networkConnectionLost)] }
            let model = try await running(f, clock: clock, lease: 12_000)
            let bound = model.state.audioDeadline
            try await until("pending") { f.audio.waiting[.checkIn] != nil }
            try await advance(clock, f, 1_000)
            try await until("suppressed") { model.audioServiceStale }
            f.audio.resume(.checkIn)
            try await until("response") { model.monitor?.stale == true }
            XCTAssertEqual(model.state.audioDeadline, bound)
            XCTAssertEqual(f.audio.decisions.count, 3)
            clock.advance(11_000)
            try await closed(model, f)
        }
    }

    func testDenialOrReplacementStopsAnEstablishedCallWithoutRetry() async throws {
        for reason in ["401", "403", "409", "malformed", "session", "denied", "native", "conflict"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            let model = try await running(f, clock: clock, lease: 13_000)
            switch reason {
            case "session": f.audio.fault = .sessionRevoked
            case "denied": f.audio.denyRenewal = true
            case "native": f.audio.refuseRenewal = true
            case "malformed": f.audio.checkErrors = [V3Error.encoding]
            case "conflict": f.audio.watchConflict = true; f.audio.watchEnd?.finish()
            default: f.audio.checkErrors = [V3Error.response(try XCTUnwrap(Int(reason)))]
            }
            if reason != "conflict" { try await advance(clock, f, 1_000) }
            try await closed(model, f)
            XCTAssertLessThanOrEqual(f.audio.checks.count, 1)
            XCTAssertEqual(f.audio.decisions.count, reason == "native" ? 4 : 3)
        }
    }

    func testDelayedRenewalDispatchRequiresAnotherRead() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let clock = ManualLeaseClock()
        f.beforeDispatch = {
            f.beforeDispatch = nil
            clock.advance(1_000)
            f.clockStart = clock.clock.now()
        }
        f.audio.hold = [.checkIn]
        let model = try await running(f, clock: clock, lease: 12_000)
        try await until("replacement read") { f.audio.waiting[.checkIn] != nil }
        XCTAssertEqual(f.audio.checks, [false])
        XCTAssertTrue(model.audioServiceStale)
        XCTAssertEqual(f.audio.decisions.count, 3)
        model.endCall(f.id)
        f.audio.resume(.checkIn)
        try await closed(model, f)
    }

    func testNearerCheckInReachesNativeGateBeforeBlockedStatisticsReturn() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let clock = ManualLeaseClock()
        let model = try await running(f, clock: clock, lease: 13_000)
        f.audio.lease = 180
        f.audio.hold = [.checkIn]
        try await advance(clock, f, 1_000)
        try await until("held read") { f.audio.waiting[.checkIn] != nil }
        f.audio.hold = [.progress]
        try await until("blocked statistics") { f.audio.waiting[.progress] != nil }
        let limit = clock.clock.now() + .milliseconds(180)
        f.audio.resume(.checkIn)
        try await until("shorter native lease") { f.owners[0].shortened.last == limit }
        XCTAssertNotNil(f.audio.waiting[.progress])
        XCTAssertEqual(f.audio.decisions.count, 3)
        clock.advance(180)
        f.audio.resume(.progress)
        try await closed(model, f)
        XCTAssertEqual(f.audio.decisions.count, 3)
    }

    func testEarlierOrdinaryReadCannotExtendOrHideALaterStop() async throws {
        for kind in ["nearer", "end", "missing", "changed"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            let model = try await running(f, clock: clock, lease: 13_000)
            let start = clock.clock.now()
            let original = f.descriptor2
            f.lease = 1_500
            f.ended = kind == "end"
            f.missing = kind == "missing"
            if kind == "changed" { f.descriptor2 = UUID().uuidString.lowercased() }
            f.hold = [.state]
            let old = Task { await model.refresh() }
            try await until("old ordinary read") { f.waiting[.state] != nil }
            f.ended = false
            f.missing = false
            f.descriptor2 = original
            f.lease = 35_000
            f.audio.lease = 35_000
            try await advance(clock, f, 1_000)
            try await until("new scoped renewal") { model.monitor?.renewals == 1 }
            f.release(.state)
            await old.value
            if kind == "nearer" {
                XCTAssertEqual(model.state.audioDeadline, start + .milliseconds(1_500))
                XCTAssertEqual(f.owners[0].shortened.last, start + .milliseconds(1_500))
                clock.advance(500)
            }
            XCTAssertTrue(f.owners[0].isRevoked || kind == "nearer", kind)
            if !f.owners[0].isRevoked && kind != "nearer" { model.endCall(f.id) }
            try await closed(model, f)
        }
    }

    func testOrdinaryReadCapsRenewalWhileCheckInIsOutstanding() async throws {
        for milliseconds in [1_500, 18_000] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            let model = try await running(f, clock: clock, lease: 13_000)
            let start = clock.clock.now()
            let cap = start + .milliseconds(milliseconds)
            f.lease = milliseconds
            f.hold = [.state]
            let old = Task { await model.refresh() }
            try await until("pending ordinary read") { f.waiting[.state] != nil }
            f.lease = 35_000
            f.audio.lease = 35_000
            f.audio.hold = [.checkIn]
            try await advance(clock, f, 1_000)
            try await until("pending renewal") { f.audio.waiting[.checkIn] != nil }
            f.release(.state)
            await old.value
            XCTAssertEqual(model.state.audioDeadline, min(cap, start + .seconds(13)))
            XCTAssertEqual(model.monitor?.renewals, 0)
            f.audio.resume(.checkIn)
            try await until("accepted renewal") { model.monitor?.renewals == 1 }
            XCTAssertEqual(f.audio.decisions.last?.deadline, cap)
            XCTAssertEqual(model.state.audioDeadline, cap)
            if milliseconds == 1_500 {
                clock.advance(500)
            } else {
                // Only the overlapping check-in inherits this limit.
                for _ in 2...6 {
                    try await advance(clock, f, 1_000)
                    try await until("fresh proof") { model.audioProgress.latest?.duplexProgress?.at == clock.clock.now() }
                }
                try await until("next renewal") { model.monitor?.renewals == 2 }
                XCTAssertEqual(model.state.audioDeadline, clock.clock.now() + .seconds(35))
                model.endCall(f.id)
            }
            try await closed(model, f)
        }
    }

    func testWatchFailuresAreBoundedEvenWhenOrdinaryRefreshWorks() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        let clock = ManualLeaseClock()
        let model = try await running(f, clock: clock)
        f.rejectWatch = .response(503)
        let id = try XCTUnwrap(model.pollID)
        let poll = Task { await model.poll(id) }
        defer { poll.cancel() }
        for (index, delay) in [350,600,1100,1050,1050,1050].enumerated() {
            if index < 4 { try await until("watch failure") { f.hits[.watch, default: 0] > index } }
            try await advance(clock, f, delay)
        }
        try await until("last watch") { f.hits[.watch, default: 0] >= 5 }
        for _ in 0..<3 { try await advance(clock, f, 900) }
        XCTAssertEqual(f.hits[.watch], 5)
        XCTAssertTrue(model.audioServiceStale)
        XCTAssertFalse(model.audioReadyForPresentation)
        XCTAssertEqual(model.audioPhase, .running)
        model.endCall(f.id)
        try await closed(model, f)
    }

    func testTerminalReplyRevokesBeforeBlockedStatisticsReturn() async throws {
        for reason in ["denied", "replacement", "permission", "conflict"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            f.audio.hold = [.checkIn]
            if reason == "denied" { f.audio.checkErrors = [V3Error.response(403)] }
            if reason == "conflict" { f.audio.checkErrors = [V3Error.response(409)] }
            let model = try await running(f, clock: clock, lease: 13_000)
            if reason == "replacement" { f.audio.fault = .sessionRevoked }
            if reason == "permission" { f.audio.denyRenewal = true }
            try await advance(clock, f, 1_000)
            try await until("held check") { f.audio.waiting[.checkIn] != nil }
            f.audio.hold = [.progress]
            try await until("statistics") { f.audio.waiting[.progress] != nil }
            f.audio.resume(.checkIn)
            try await until("early revocation") { f.owners[0].isRevoked }
            XCTAssertNotNil(f.audio.waiting[.progress])
            XCTAssertEqual(f.audio.decisions.count, 3)
            f.audio.resume(.progress)
            try await closed(model, f)
        }
    }

    func testInterruptionAndExpiryDuringBothRenewalWaitsRetireBeforeLateResult() async throws {
        for point in [InitialAudioFixture.Point.checkIn, .renewal] {
            for cause in ["end", "background", "inactive", "expiry", "peer", "permission"] {
                let f = try AttemptFixture()
                defer { f.clean() }
                let clock = ManualLeaseClock()
                f.audio.hold = [point]
                let model = try await running(f, clock: clock, lease: 12_000)
                try await until("held") { f.audio.waiting[point] != nil }
                switch cause {
                case "end": model.endCall(f.id)
                case "background": model.sceneChanged(.background)
                case "inactive": model.sceneChanged(.inactive)
                case "expiry": clock.advance(12_000)
                case "peer": f.ended = true; await model.refresh()
                default:
                    f.audio.granted = false
                    if point == .renewal { f.audio.resume(point) }
                }
                try await until("revoke") { f.owners[0].isRevoked }
                let count = f.audio.decisions.count
                f.audio.resume(point)
                try await closed(model, f)
                XCTAssertEqual(f.audio.decisions.count, count)
            }
        }
    }

    func testTimerWaitsForNativeAcceptanceAndInFlightReadCanOnlyShorten() async throws {
        for change in ["unchanged", "shorter", "stale", "expired"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            f.audio.hold = [.renewal]
            let model = try await running(f, clock: clock, lease: 13_000)
            let original = try XCTUnwrap(model.state.audioDeadline)
            f.audio.lease = 35_000
            try await advance(clock, f, 1_000)
            try await until("resampling") { f.audio.waiting[.renewal] != nil }
            XCTAssertEqual(model.state.audioDeadline, original)
            XCTAssertEqual(model.monitor?.renewals, 0)
            let now = clock.clock.now()
            var expected = now + .seconds(35)
            if change == "shorter" {
                f.lease = 15_000
                await model.refresh()
                expected = now + .seconds(15)
                XCTAssertEqual(f.owners[0].shortened.last, expected)
            } else if change == "stale" {
                f.rejectRequest = .response(503, retryAfterSeconds: 3)
                await model.refresh()
                f.rejectRequest = nil
                expected = original
                XCTAssertTrue(model.audioServiceStale)
                XCTAssertEqual(f.owners[0].shortened.last, original)
            } else if change == "expired" {
                clock.advance(12_000)
                try await until("original deadline") { f.owners[0].isRevoked }
            }
            let before = f.audio.advances
            f.audio.resume(.renewal)
            if change != "expired" {
                try await until("new snapshot after decision") { f.audio.advances >= before + 2 }
                XCTAssertEqual(model.state.audioDeadline, expected)
                XCTAssertEqual(model.monitor?.renewals, change == "stale" ? 0 : 1)
                XCTAssertEqual(model.audioReadyForPresentation, change != "stale")
                model.endCall(f.id)
            }
            try await closed(model, f)
        }
    }

    func testRelayOutageKeepsTheSameCursorAndNeedsBothAReplyAndARead() async throws {
        let f = try AttemptFixture()
        defer { f.clean() }
        f.holdMonitoredPull = true
        f.pullFailures = [URLError(.networkConnectionLost), V3Error.relayPullPending]
        let model = try await running(f)
        f.audio.hold = [.checkIn]
        let original = try XCTUnwrap(model.state.audioDeadline)
        f.monitoredPull?.finish()
        try await until("stale") { model.audioServiceStale }
        XCTAssertFalse(model.audioReadyForPresentation)
        try await until("pending") { f.pulls.count == 3 && f.monitoredPull != nil }
        f.monitoredPull?.finish()
        try await until("retry") { f.pulls.count == 4 && f.monitoredPull != nil }
        XCTAssertEqual(f.pulls, [0, 1, 1, 1])
        XCTAssertTrue(f.audio.checks.isEmpty)
        XCTAssertTrue(model.audioServiceStale)
        f.monitoredPull?.finish()
        try await until("scoped read") { f.audio.waiting[.checkIn] != nil }
        XCTAssertEqual(f.audio.checks, [false])
        XCTAssertTrue(model.audioServiceStale)
        f.audio.resume(.checkIn)
        try await until("current") { model.audioReadyForPresentation }
        XCTAssertEqual(model.state.audioDeadline, original)
        model.endCall(f.id)
        try await closed(model, f)
    }

    func testEstablishedPresenceLossNeedsCurrentProofAndPrematureSuccessIsTerminal() async throws {
        for cause in ["short", "loss", "conflict", "missing"] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let model = try await running(f)
            switch cause {
            case "loss": f.audio.watchError = URLError(.networkConnectionLost)
            case "conflict": f.audio.watchConflict = true
            case "missing":
                f.audio.watchError = V3Error.response(503)
                f.missing = true
            default: break
            }
            f.audio.hold = [.checkIn]
            f.audio.watchEnd?.finish()
            if cause == "loss" {
                try await until("interrupted") { model.audioServiceStale }
                try await until("same wait") { f.audio.watchCount == 2 && f.audio.waiting[.checkIn] != nil }
                XCTAssertEqual(f.audio.checks, [false])
                XCTAssertFalse(model.audioReadyForPresentation)
                f.audio.resume(.checkIn)
                try await until("reconfirmed") { model.audioReadyForPresentation }
                XCTAssertEqual(model.monitor?.rotations, 0)
                model.endCall(f.id)
            } else if cause == "missing" {
                try await until("lost") { model.audioServiceStale }
                await model.refresh()
            }
            try await closed(model, f)
        }
    }

    func testFrozenCounterNeverExtendsOrRepairsExpiredSession() async throws {
        for delay in [1_999, 2_000, 2_001] {
            let f = try AttemptFixture()
            defer { f.clean() }
            let clock = ManualLeaseClock()
            let model = try await running(f, clock: clock, lease: 13_000)
            f.audio.noProgress = true
            clock.advance(1_000)
            f.clockStart = clock.clock.now()
            try await until("old sample suppressed") { !model.audioReadyForPresentation }
            XCTAssertTrue(f.audio.checks.isEmpty)
            f.audio.noProgress = false
            clock.advance(delay - 1_000)
            f.clockStart = clock.clock.now()
            if delay == 1_999 {
                try await until("fresh before boundary") { model.monitor?.renewals == 1 }
                XCTAssertTrue(model.audioReadyForPresentation)
                model.endCall(f.id)
            }
            try await closed(model, f)
            XCTAssertEqual(f.audio.checks, delay < 2_000 ? [true] : [])
        }
    }
}
#endif
