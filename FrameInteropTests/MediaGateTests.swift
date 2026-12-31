import XCTest

final class MediaGateTests: XCTestCase {
    private let all = Set(MediaGate.Requirement.allCases)
    private func marker(_ format: MediaFormat, _ n: UInt32) -> MediaMarker {
        format == .liveKit ? .rtp(42, n) : .counter(UInt64(n))
    }
    private func active(_ format: MediaFormat) throws -> MediaGate {
        let gate = MediaGate(format, deadline: 100)
        let probe = marker(format, 1)
        XCTAssertTrue(gate.arm(all, now: 0))
        XCTAssertFalse(gate.ready(peerReady: true, now: 0))
        let work = try XCTUnwrap(gate.begin(.probe, marker: probe, now: 1))
        XCTAssertTrue(gate.finish(work, protected: true, now: 2))
        XCTAssertFalse(gate.finish(work, protected: true, now: 2))
        XCTAssertFalse(gate.ready(peerReady: true, now: 2))
        XCTAssertEqual(gate.receive(probe, authenticated: true, now: 3), .verifiedProbe)
        XCTAssertFalse(gate.ready(peerReady: false, now: 3))
        XCTAssertTrue(gate.ready(peerReady: true, now: 4))
        XCTAssertFalse(gate.activate(peerFinalProbe: probe, bothActive: false, now: 5))
        XCTAssertNil(gate.begin(.signal, marker: marker(format, 2), now: 5))
        XCTAssertEqual(gate.receive(marker(format, 4), authenticated: true, now: 5), .discard)
        XCTAssertTrue(gate.activate(peerFinalProbe: marker(format, 3), bothActive: true, now: 6))
        return gate
    }
    func testAllInstallationRequirementsAreMandatory() {
        for format in MediaFormat.allCases {
            for missing in all {
                let g = MediaGate(format, deadline: 5)
                XCTAssertFalse(g.arm(all.subtracting([missing]), now: 1))
                XCTAssertNil(g.begin(.probe, marker: marker(format, 0), now: 1))
                XCTAssertNil(g.begin(.signal, marker: marker(format, 1), now: 1))
                XCTAssertEqual(g.receive(marker(format, 0), authenticated: true, now: 1), .discard)
                XCTAssertFalse(g.arm(all, now: 5))
                XCTAssertFalse(g.arm(all, now: 6))
            }
        }
    }
    func testLostFinalProbeDuplicateReorderAndAuthenticationFailure() throws {
        for format in MediaFormat.allCases {
            let g = try active(format)
            for n in [1,2,3] { XCTAssertEqual(g.receive(marker(format, UInt32(n)), authenticated: true, now: 7), .discard) }
            XCTAssertEqual(g.receive(marker(format, 5), authenticated: true, now: 7), .deliver)
            for n in [5,4] { XCTAssertEqual(g.receive(marker(format, UInt32(n)), authenticated: true, now: 7), .discard) }
            XCTAssertEqual(g.receive(marker(format, 6), authenticated: false, now: 7), .discard)
            XCTAssertEqual(g.receive(marker(format, 6), authenticated: true, now: 8), .discard)
            XCTAssertEqual(g.stage, .closed)
        }
    }
    func testRetiredWorkNeverCrossesReplacement() throws {
        for format in MediaFormat.allCases {
            for change in MediaGate.Change.allCases {
                let g = try active(format)
                let stale = try XCTUnwrap(g.begin(.signal, marker: marker(format, 4), now: 10))
                g.invalidate(change)
                XCTAssertFalse(g.finish(stale, protected: true, now: 11))
                XCTAssertEqual(g.receive(marker(format, 5), authenticated: true, now: 11), .discard)
                XCTAssertFalse(g.arm(all, now: 12))
                let next = try active(format)
                let fresh = try XCTUnwrap(next.begin(.signal, marker: marker(format, 4), now: 11))
                XCTAssertFalse(next.finish(stale, protected: true, now: 12))
                XCTAssertTrue(next.finish(fresh, protected: true, now: 12))
            }
        }
    }
    func testExpiryOrFailedSealWhilePending() throws {
        for format in MediaFormat.allCases {
            for expired in [false, true] {
                let g = try active(format)
                let item = try XCTUnwrap(g.begin(.signal, marker: marker(format, 4), now: 98))
                XCTAssertFalse(g.finish(item, protected: expired, now: expired ? 100 : 99))
                XCTAssertNil(g.begin(.signal, marker: marker(format, 5), now: 100))
                XCTAssertEqual(g.stage, .closed)
            }
        }
    }
    func testDecoderCompletionChecksGenerationDeadlineAndConsumption() throws {
        for format in MediaFormat.allCases {
            let g = try active(format)
            XCTAssertNil(g.playout)
            XCTAssertEqual(g.receive(marker(format, 4), authenticated: true, now: 8), .deliver)
            let first = try XCTUnwrap(g.playout)
            XCTAssertTrue(g.render(first, now: 9))
            XCTAssertFalse(g.render(first, now: 10))
            XCTAssertEqual(g.receive(marker(format, 5), authenticated: true, now: 11), .deliver)
            let late = try XCTUnwrap(g.playout)
            XCTAssertFalse(g.render(late, now: 100))
            for change in MediaGate.Change.allCases {
                let current = try active(format)
                XCTAssertEqual(current.receive(marker(format, 4), authenticated: true, now: 8), .deliver)
                let permit = try XCTUnwrap(current.playout)
                XCTAssertFalse(current.render(late, now: 9))
                current.invalidate(change)
                XCTAssertFalse(current.render(permit, now: 10))
            }
        }
        let rtp = try active(.liveKit)
        XCTAssertEqual(rtp.receive(.rtp(30, 4), authenticated: true, now: 9), .discard)
        XCTAssertEqual(rtp.stage, .closed)
    }
    func testTimeAndCounterLimits() throws {
        var r = MediaOrder(.liveKit)
        XCTAssertTrue(r.admit(.rtp(99, .max - 10)))
        XCTAssertTrue(r.admit(.rtp(99, 2)))
        XCTAssertFalse(r.admit(.rtp(99, 2)))
        XCTAssertFalse(r.admit(.rtp(99, 1)))
        XCTAssertFalse(r.admit(.rtp(100, 3)))
        XCTAssertTrue(r.admit(.rtp(99, 0x7ffffff4)))
        XCTAssertFalse(r.admit(.rtp(99, 0x7ffffff5)))
        XCTAssertFalse(r.admit(.counter(1)))
        var s = MediaOrder(.sframe)
        XCTAssertTrue(s.admit(.counter(0)))
        XCTAssertFalse(s.admit(.counter(0)))
        XCTAssertTrue(s.admit(.counter(UInt64(UInt32.max)-1)))
        XCTAssertFalse(s.admit(.counter(UInt64(UInt32.max))))
        XCTAssertFalse(s.admit(.counter(.max)))
        for fmt in MediaFormat.allCases {
            let g = try active(fmt)
            XCTAssertNil(g.begin(.signal, marker: marker(fmt,1), now: 8))
            XCTAssertEqual(g.stage, .closed)
        }
    }
}
