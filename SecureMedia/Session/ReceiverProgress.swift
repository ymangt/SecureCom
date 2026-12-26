import Foundation

// The receiver identifier, RTP counters and authenticated media must advance
// together. The statistics read itself never counts toward the sampling gap.
struct ReceiverProgress {
    enum Invalid: Error { case progress }
    private var stream: (String,UInt)?
    private var previous: (stamp:Double, count:UInt64, authenticated:UInt64)?
    private var firstCompleted: ContinuousClock.Instant?
    private(set) var latest: ContinuousClock.Instant?
    var complete: Bool { latest != nil }

    mutating func observe(id: String, source: UInt, stamp: Double, packets: UInt64,
                          authenticated: UInt64, started: ContinuousClock.Instant,
                          completed: ContinuousClock.Instant) throws {
        guard !id.isEmpty, source > 0, stamp.isFinite, started <= completed,
              completed < started.advanced(by:.seconds(1)) else { throw Invalid.progress }
        if let stream, (stream.0 != id || stream.1 != source) { throw Invalid.progress }
        stream = (id,source)
        if let previous {
            guard packets >= previous.count, stamp >= previous.stamp,
                  authenticated >= previous.authenticated else { throw Invalid.progress }
            guard stamp > previous.stamp, packets > previous.count, authenticated > previous.authenticated
            else { return }
            if let firstCompleted {
                if started >= firstCompleted.advanced(by:.milliseconds(100)) { latest = started }
            } else { firstCompleted = completed }
        }
        previous = (stamp,packets,authenticated)
    }
    func requireFresh(at now: ContinuousClock.Instant = .now) throws {
        guard let latest, now >= latest, now < latest.advanced(by:.seconds(1)) else { throw Invalid.progress }
    }
}
