import Foundation

// Non-Sendable, synchronous owner. No await or suspension inside an exchange.
// Only opaque TLS bytes cross between owners. No token or media APIs are linked.
final class PeerHarness {
    enum Failure: Error { case create, state, binding, tls, framing, acceptance, transport, agreement, expired }
    enum Stage { case fresh, connecting, verified, confirming, accepting, accepted, matching, matched, consumed, closed }

    private var session: OpaquePointer?
    private(set) var stage = Stage.fresh
    private var binding: ApprovalV3.Verified?
    private var pending = Data()
    private let now: () -> ContinuousClock.Instant
    let spki: Data

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) throws {
        self.now = now
        guard let p = sc_create() else { throw Failure.create }
        var bytes = [UInt8](repeating: 0, count: 1974)
        guard sc_public(p, &bytes, bytes.count) == 1 else { sc_free(p); throw Failure.create }
        session = p
        spki = Data(bytes)
    }
    deinit { sc_free(session) }

    func close() {
        stage = .closed
        sc_free(session)
        session = nil
        binding = nil
        pending.removeAll()
    }

    private func require(_ ok: Bool, _ error: Failure) throws {
        if let binding, now() >= binding.deadline { close(); throw Failure.expired }
        if !ok { close(); throw error }
    }

    func endOfStream() throws {
        close()
        throw Failure.transport
    }

    func start(_ local: ApprovalV3.Verified, fixture: SCFixture = SC_NORMAL) throws {
        try require(stage == .fresh, .state)
        try require(local.own == spki, .binding)
        binding = local
        try require(now() < local.deadline, .expired)
        try require(sc_start(session, local.client ? 1 : 0, Array(local.peer),
                             local.peer.count, fixture) == 1, .tls)
        stage = .connecting
    }

    func step() throws {
        try require(stage == .connecting, .state)
        try require(sc_step(session) == 1, .tls)
        if sc_state(session) == SC_VERIFIED { stage = .verified }
    }

    func drain(limit: Int = 8192) throws -> Data {
        try require((1...8192).contains(limit), .transport)
        var bytes = [UInt8](repeating: 0, count: limit)
        let n = sc_drain(session, &bytes, limit)
        try require(n >= 0, .tls)
        return Data(bytes.prefix(Int(n)))
    }

    func receive(_ wire: Data) throws {
        try require(!wire.isEmpty && wire.count <= 8192, .transport)
        try require(sc_receive(session, Array(wire), wire.count) == 1, .transport)
    }

    private func frame(_ type: UInt8, incoming: Bool) throws -> Data {
        guard let binding else { throw Failure.state }
        let sender = incoming ? 3 - binding.slot : binding.slot
        // The fixture simulates authorization only for generation one, without recovery.
        var body = Data([type, sender]) + ApprovalV3.be(UInt32(type <= 2 ? 0 : 1))
        body += binding.transcript
        if type > 2 { body.append(0) }
        return try ApprovalV3.field(body)
    }

    private func send(_ type: UInt8) throws {
        let bytes = try frame(type, incoming: false)
        try require(sc_send_control(session, Array(bytes), bytes.count) == 1, .tls)
    }

    func confirm() throws {
        try require(stage == .verified, .state)
        try send(1)
        stage = .confirming
    }

    // Called only after a simulated grant. No service credentials in this target.
    func startGeneration() throws {
        try require(stage == .accepted, .state)
        if binding?.client == true { try send(3) }
        stage = .matching
        try consume()
    }

    #if !PEER_ENDPOINT
    func distinctFrom(_ separate: PeerHarness) throws -> Bool {
        try require(stage == .matched, .state)
        try separate.require(separate.stage == .matched, .state)
        guard stage == .matched, separate.stage == .matched, let binding,
              binding.transcript != separate.binding?.transcript else { throw Failure.state }
        let g = try ApprovalV3.generation(binding.transcript, number: 1)
        return sc_distinct(session, separate.session, Array(g), g.count) == 1
    }
    #endif

    func process() throws {
        try require([Stage.confirming, .accepting, .accepted, .matching, .matched].contains(stage), .state)
        while true {
            var bytes = [UInt8](repeating: 0, count: 514)
            let n = sc_read_control(session, &bytes, bytes.count)
            try require(n >= 0, .tls)
            if n == 0 { return }
            pending.append(contentsOf: bytes.prefix(Int(n)))
            try consume()
        }
    }

    // Only one exact START (including a partial prefix) may wait for the
    // responder's grant. Never acknowledge it until the grant is current.
    private func consume() throws {
        while !pending.isEmpty {
            let type: UInt8
            switch stage {
            case .confirming: type = 1
            case .accepting: type = 2
            case .accepted where binding?.client == false:
                let start = try frame(3, incoming: true)
                try require(start.starts(with: pending), .acceptance)
                return
            case .matching: type = binding?.client == true ? 4 : 3
            default: close(); throw Failure.state
            }
            let expected = try frame(type, incoming: true)
            let n = min(pending.count, expected.count)
            try require(pending.prefix(n) == expected.prefix(n), .acceptance)
            if n < expected.count { return }
            pending.removeFirst(n)
            switch type {
            case 1: try send(2); stage = .accepting
            case 2: stage = .accepted
            case 3: try send(4); stage = .matched
            default: stage = .matched
            }
        }
    }

    #if !PEER_ENDPOINT
    func sendFixture(_ plaintext: Data) throws {
        try require(sc_send_control(session, Array(plaintext), plaintext.count) == 1, .tls)
    }

    // A second context here is a separation check only. No recovery or media is installed.
    func checkAgreement(with other: PeerHarness) throws {
        defer { close(); other.close() }
        try require(stage == .matched, .acceptance)
        try other.require(other.stage == .matched, .acceptance)
        guard stage == .matched, other.stage == .matched, pending.isEmpty, other.pending.isEmpty,
              let binding, let opposite = other.binding, binding.transcript == opposite.transcript,
              binding.slot != opposite.slot, binding.client != opposite.client,
              binding.peer == other.spki, opposite.peer == spki else { throw Failure.acceptance }
        stage = .consumed
        other.stage = .consumed
        let g = try ApprovalV3.generation(binding.transcript, number: 1)
        let next = try ApprovalV3.generation(binding.transcript, number: 2)
        guard sc_compare(session, other.session, Array(g), Array(next), g.count) == 1
        else { throw Failure.agreement }
    }
    #endif
}
