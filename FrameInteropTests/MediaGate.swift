// Isolated synchronous contract model. One instance per direction per generation.
// The shipping WebRTC path does not call this gate.
enum MediaFormat: String, CaseIterable { case liveKit, sframe }
enum MediaMarker: Equatable {
    case rtp(UInt32, UInt32)
    case counter(UInt64)
}
struct MediaOrder {
    let format: MediaFormat
    private var first: MediaMarker?
    private(set) var last: MediaMarker?
    init(_ format: MediaFormat) { self.format = format }

    // Reject discontinuities and stop before half a timestamp space. Compare
    // the authenticated original timestamp, never the forwarded RTP timestamp.
    mutating func admit(_ marker: MediaMarker) -> Bool {
        switch (format, marker) {
        case (.liveKit, .rtp(let ssrc, let t)):
            guard ssrc != 0 else { return false }
            if case .rtp(let source, let start) = first, case .rtp(_, let previous) = last {
                guard source == ssrc, t &- start < 0x80000000, t &- start > previous &- start else { return false }
            }
        case (.sframe, .counter(let c)):
            guard c < UInt64(UInt32.max) else { return false }
            if case .counter(let old) = last, c <= old { return false }
        default: return false
        }
        if first == nil { first = marker }
        last = marker
        return true
    }
}

final class MediaGate {
    enum Stage { case parked, probing, ready, active, closed }
    enum Requirement: CaseIterable {
        case sender, receiver, key, manager, expectedSource, opus, track, localArmed, peerArmed
    }
    enum Change: CaseIterable {
        case senderFailure, detach, republish, fullReconnect, quickReconnect, key, participant, track, grant, stop
    }
    enum Content { case probe, signal }
    fileprivate final class Generation {}
    private let generation = Generation()
    struct Work {
        fileprivate let owner: Generation
        fileprivate let ordinal: UInt64
        fileprivate let content: Content
    }
    private(set) var stage = Stage.parked
    private var sender, receiver: MediaOrder
    private let deadline: UInt64
    private var pending: UInt64?
    private var count: UInt64 = 0
    private var probeSent = false
    private var probeSeen = false
    private var barrier: MediaOrder?
    // A decoder can finish after the lease or generation has ended. Only
    // the most recently admitted signal frame may reach the modeled sink.
    final class Permit { fileprivate init() {} }
    private(set) var playout: Permit?
    init(_ format: MediaFormat, deadline: UInt64) {
        self.deadline = deadline
        sender = MediaOrder(format)
        receiver = MediaOrder(format)
    }
    private func current(_ now: UInt64) -> Bool {
        if now >= deadline { invalidate(.grant) }
        return stage != .closed
    }
    func invalidate(_ reason: Change) {
        stage = .closed
        pending = nil
        barrier = nil
        playout = nil
    }
    func arm(_ installed: Set<Requirement>, now: UInt64) -> Bool {
        guard current(now), stage == .parked, installed == Set(Requirement.allCases) else { return false }
        stage = .probing
        return true
    }
    func begin(_ content: Content, marker: MediaMarker, now: UInt64) -> Work? {
        guard current(now), pending == nil,
              (content == .probe && stage == .probing) || (content == .signal && stage == .active)
        else { return nil }
        // Reserve before encryption. Failure retires the generation.
        guard sender.admit(marker) else { invalidate(.senderFailure); return nil }
        count += 1
        pending = count
        return Work(owner: generation, ordinal: count, content: content)
    }
    func finish(_ item: Work, protected: Bool, now: UInt64) -> Bool {
        guard current(now), item.owner === generation, pending == item.ordinal else { return false }
        pending = nil
        guard protected else { invalidate(.key); return false }
        if item.content == .probe { probeSent = true }
        return true
    }
    enum Result { case discard, verifiedProbe, deliver }
    func receive(_ marker: MediaMarker, authenticated: Bool, now: UInt64) -> Result {
        guard current(now), stage != .parked else { return .discard }
        guard authenticated else { invalidate(.key); return .discard }
        guard stage == .probing || stage == .active else { return .discard }
        if case .rtp(let source, _) = receiver.last, case .rtp(let observed, _) = marker, source != observed {
            invalidate(.track)
            return .discard
        }
        if var watermark = barrier, !watermark.admit(marker) { return .discard }
        guard receiver.admit(marker) else { return .discard }
        if stage == .probing { probeSeen = true; return .verifiedProbe }
        playout = Permit()
        return .deliver
    }
    func render(_ permit: Permit, now: UInt64) -> Bool {
        guard current(now), stage == .active, permit === playout else { return false }
        playout = nil
        return true
    }
    func ready(peerReady: Bool, now: UInt64) -> Bool {
        guard current(now), stage == .probing, pending == nil, probeSent, probeSeen, peerReady else { return false }
        stage = .ready
        return true
    }
    func activate(peerFinalProbe: MediaMarker, bothActive: Bool, now: UInt64) -> Bool {
        guard current(now), stage == .ready, bothActive else { return false }
        var watermark = receiver
        // The final peer probe may have been lost, but cannot predate one already observed.
        guard peerFinalProbe == receiver.last || watermark.admit(peerFinalProbe)
        else { invalidate(.track); return false }
        barrier = watermark
        stage = .active
        return true
    }
}
