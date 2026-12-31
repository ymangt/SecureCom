import XCTest
@testable import SecureCom

final class CallAttemptDriverTests: XCTestCase {
    func testPushHasOneStableHeadAndOnlyAnExactAckConsumesIt() throws {
        var pipe = OrderedRelay()
        let block = Data(repeating: 5, count: 8192)
        try pipe.enqueue([block + Data([3]), Data([7])])
        let first = try XCTUnwrap(pipe.head)
        XCTAssertEqual(first.sequence, 1)
        XCTAssertEqual(first.bytes, block)
        XCTAssertThrowsError(try pipe.acknowledge(0))
        XCTAssertThrowsError(try pipe.acknowledge(2))
        XCTAssertEqual(pipe.head, first)
        try pipe.acknowledge(1)
        XCTAssertEqual(pipe.head?.bytes, Data([3]))
        XCTAssertThrowsError(try pipe.acknowledge(1))
        try pipe.acknowledge(2)
        XCTAssertEqual(pipe.head?.bytes, Data([7]))
        try pipe.acknowledge(3)
        XCTAssertNil(pipe.head)
        XCTAssertThrowsError(try pipe.acknowledge(3))
    }

    func testSuspendedPushCannotCauseUnboundedBufferingOrSequenceWrap() throws {
        var pipe = OrderedRelay()
        XCTAssertThrowsError(try pipe.enqueue([Data()]))
        XCTAssertThrowsError(try pipe.enqueue([Data(repeating: 5, count: 65537)]))
        XCTAssertNil(pipe.head)
        try pipe.enqueue(Array(repeating: Data([8]), count: 8))
        XCTAssertThrowsError(try pipe.enqueue([Data([8])]))
        for i in UInt32(1)...8 { try pipe.acknowledge(i) }
        XCTAssertNil(pipe.head)
        var boundary = OrderedRelay(sent: .max - 1, consumed: .max - 1)
        try boundary.enqueue([Data([1])])
        XCTAssertEqual(boundary.head?.sequence, .max)
        try boundary.acknowledge(.max)
        XCTAssertThrowsError(try boundary.enqueue([Data([2])]))
        try boundary.consume(.max)
        XCTAssertThrowsError(try boundary.consume(0))
    }

    func testPullRejectsRepeatedOrSkippedBytesAndDoesNotAdvanceOnRefusal() throws {
        var pipe = OrderedRelay()
        XCTAssertThrowsError(try pipe.consume(2))
        XCTAssertEqual(pipe.consumed, 0)
        try pipe.consume(1)
        XCTAssertThrowsError(try pipe.consume(1))
        XCTAssertEqual(pipe.consumed, 1)
        try pipe.consume(2)
        XCTAssertEqual(pipe.consumed, 2)
    }

    func testRetryOnlyForTransientTransportAndRespectsLeaseAndServerFloor() {
        let now = ContinuousClock.now
        func delay(_ error: Error, _ attempt: Int, _ seconds: Int = 10) -> Duration? {
            OrderedRelay.delay(for: error, retry: attempt, now: now, limit: now + .seconds(seconds))
        }
        XCTAssertGreaterThanOrEqual(delay(V3Error.response(503, retryAfterSeconds: 2), 0) ?? .zero, .seconds(2))
        XCTAssertNil(delay(V3Error.response(429, retryAfterSeconds: 2), 1, 2))
        XCTAssertNil(delay(V3Error.response(429, retryAfterSeconds: .max), 1))
        for attempt in 0..<4 {
            let floor = Duration.milliseconds(100 << attempt)
            for _ in 0..<64 {
                let actual = delay(URLError(.timedOut), attempt) ?? .zero
                XCTAssertGreaterThanOrEqual(actual - floor, .milliseconds(15))
                XCTAssertLessThanOrEqual(actual - floor, .milliseconds(78))
            }
        }
        XCTAssertNil(delay(URLError(.timedOut), 4))
        XCTAssertNil(delay(URLError(.cancelled), 0))
        XCTAssertNil(delay(V3Error.response(409), 0))
        XCTAssertNil(delay(V3Error.encoding, 0))
    }

    func testPendingBudgetCoversOneSixSecondWaitWithoutResettingTransportOrLease() throws {
        let id = UUID().uuidString.lowercased()
        let pull = V3Request.relayPull(callID: id, after: 8)
        let start = ContinuousClock.now, lease = start + .seconds(35)
        var retries = OrderedRelay.Retries()
        XCTAssertNil(retries.delay(for: V3Error.relayPullPending,
                                  route: .relayPush(callID: id, seq: 1, data: Data([1])), now: start, limit: lease))
        XCTAssertNil(retries.delay(for: V3Error.response(409), route: pull, now: start, limit: lease))
        XCTAssertNil(retries.retryUntil)
        var now = start
        for _ in 0..<6 {
            let delay = try XCTUnwrap(retries.delay(for: V3Error.relayPullPending, route: pull, now: now, limit: lease))
            XCTAssertGreaterThan(delay, .seconds(1))
            XCTAssertLessThanOrEqual(delay, .milliseconds(1078))
            XCTAssertEqual(retries.retryUntil, start + .seconds(8))
            now += delay
        }
        XCTAssertGreaterThan(now, start + .seconds(6))
        XCTAssertNil(retries.delay(for: V3Error.relayPullPending, route: pull, now: now, limit: lease))

        var short = OrderedRelay.Retries()
        XCTAssertNil(short.delay(for: V3Error.relayPullPending, route: pull, now: start, limit: start + .seconds(1)))
        XCTAssertNil(short.delay(for: URLError(.timedOut), route: pull, now: start + .seconds(1), limit: lease))
        var mixed = OrderedRelay.Retries()
        for _ in 0..<4 {
            XCTAssertNotNil(mixed.delay(for: URLError(.networkConnectionLost), route: pull, now: start, limit: lease))
            XCTAssertNotNil(mixed.delay(for: V3Error.relayPullPending, route: pull, now: start, limit: lease))
        }
        XCTAssertNil(mixed.delay(for: URLError(.networkConnectionLost), route: pull, now: start, limit: lease))
        XCTAssertNil(mixed.delay(for: V3Error.relayPullPending, route: pull, now: start + .seconds(7), limit: lease))
        XCTAssertNil(mixed.delay(for: V3Error.response(429, retryAfterSeconds: 10), route: pull, now: start, limit: lease))
    }
}
