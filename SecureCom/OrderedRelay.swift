import Foundation
import Security

/// Only the attempt's consumer mutates either cursor. The first pending chunk
/// remains immutable across a failed POST, even when a pull produces more data.
nonisolated struct OrderedRelay {
    struct Chunk: Equatable, Sendable {
        let sequence: UInt32
        let bytes: Data
    }

    private var sent: UInt32
    private(set) var consumed: UInt32
    private var pending = [Chunk]()
    var head: Chunk? { pending.first }

    init(sent: UInt32 = 0, consumed: UInt32 = 0) {
        self.sent = sent
        self.consumed = consumed
    }

    mutating func enqueue(_ records: [Data]) throws {
        var next = pending
        for record in records {
            guard !record.isEmpty, record.count <= 8 * 8192 else { throw V3Error.size }
            var remaining = record[...]
            while !remaining.isEmpty {
                guard next.count < 8, sent < UInt32.max - UInt32(next.count) else { throw V3Error.size }
                let bytes = remaining.prefix(8192)
                next.append(Chunk(sequence: sent + UInt32(next.count) + 1, bytes: Data(bytes)))
                remaining = remaining.dropFirst(bytes.count)
            }
        }
        pending = next
    }

    mutating func acknowledge(_ sequence: UInt32) throws {
        guard sequence == head?.sequence else { throw V3Error.invalid }
        pending.removeFirst()
        sent = sequence
    }

    mutating func consume(_ sequence: UInt32) throws {
        guard consumed < .max, sequence == consumed + 1 else { throw V3Error.invalid }
        consumed = sequence
    }

    static func isPending(_ error: Error, route: V3Request) -> Bool {
        guard case V3Error.relayPullPending = error, case .relayPull = route else { return false }
        return true
    }

    /// One budget per immutable exchange. A lost connection can leave a
    /// six-second pull open. Neither kind of failure resets the other budget.
    struct Retries {
        private var transient = 0
        private var pending = 0
        private(set) var retryUntil: ContinuousClock.Instant?

        mutating func delay(for error: Error, route: V3Request, now: ContinuousClock.Instant,
                            limit: ContinuousClock.Instant) -> Duration? {
            if OrderedRelay.isPending(error, route: route) {
                guard pending < 6 else { return nil }
                // Allow for transport and jitter. This caps new requests,
                // never the lifetime of the call or the server's own wait.
                let end = min(retryUntil ?? now + .seconds(8), limit)
                retryUntil = end
                pending += 1
                return OrderedRelay.jittered(.seconds(1), now: now, limit: end)
            }
            let delay = OrderedRelay.delay(for: error, retry: transient, now: now,
                                           limit: min(limit, retryUntil ?? limit))
            if delay != nil { transient += 1 }
            return delay
        }
    }

    static func delay(for error: Error, retry: Int, now: ContinuousClock.Instant,
                      limit: ContinuousClock.Instant) -> Duration? {
        guard (0..<4).contains(retry) else { return nil }
        let floor: Duration
        switch error {
        case V3Error.response(let status, let seconds) where [429, 503].contains(status):
            floor = .seconds(Int64(seconds ?? 0))
        case let url as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(url.code):
            floor = .zero
        default: return nil
        }
        return jittered(max(floor, .milliseconds(100 << retry)), now: now, limit: limit)
    }

    static func jittered(_ floor: Duration, now: ContinuousClock.Instant,
                                 limit: ContinuousClock.Instant) -> Duration? {
        // Desynchronize retries only. The server floor and the local
        // deadline remain authoritative for every possible delay.
        var sample: UInt8 = 0
        guard SecRandomCopyBytes(kSecRandomDefault, 1, &sample) == errSecSuccess else { return nil }
        let jitter = 15 + Int(sample & 0x3f)
        let delay = floor + .milliseconds(jitter)
        return now.duration(to: limit) > delay ? delay : nil
    }
}
