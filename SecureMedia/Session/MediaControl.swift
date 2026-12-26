import Foundation

// One ordered TLS application stream. Sending and receiving have independent
// prerequisites. Never treat a successful local write as peer acceptance.
struct MediaControl {
    typealias V = ApprovalV3
    enum Kind: UInt8 {
        case confirm = 1, accept, start, match, track, armed, ready, pause, parked
        case available, close, tokenDone
        // 13 belongs to the legacy GCM fixture.
        case active = 14, receipt
    }
    enum Invalid: Error { case format, prefix, length, binding, sequence }
    let slot: UInt8
    let transcript: Data

    init(slot: UInt8, transcript: Data) throws {
        guard V.suite == 2, (1...2).contains(slot), transcript.count == 32 else { throw Invalid.binding }
        self.slot = slot
        self.transcript = transcript
    }

    static func sid(_ value: String) throws -> Data {
        guard (1...128).contains(value.utf8.count),
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Invalid.format }
        return try V.field(value)
    }

    static func tracks(_ g: Data, _ ids: [String]) throws -> Data {
        guard g.count == 32, ids.count == 2, ids[0] != ids[1] else { throw Invalid.binding }
        return try V.hash(V.field("SecureCom SFrame tracks v3") + g + sid(ids[0]) + sid(ids[1]))
    }

    static func recovery(_ id: String?) throws -> Data {
        guard let id else { return Data([0]) }
        return try Data([1]) + V.uuid(id)
    }

    private func header(_ kind: Kind, _ n: UInt32, _ size: Int, remote: Bool) throws -> Data {
        guard (0...474).contains(size), (kind == .confirm || kind == .accept) == (n == 0)
        else { throw Invalid.length }
        return V.be(UInt16(size + 38)) + Data([kind.rawValue, remote ? 3-slot : slot]) + V.be(n) + transcript
    }
    func encode(_ kind: Kind, _ n: UInt32, _ payload: Data = Data()) throws -> Data {
        try header(kind, n, payload.count, remote: false) + payload
    }

    // Validate the prefix even if a local grant or SDK operation is pending.
    // A deferred message may occupy one frame including its partial prefix.
    func take(_ pending: inout Data, _ kind: Kind, _ n: UInt32, _ prefix: Data = Data(),
              suffix: Int = 0, waiting: Bool = false) throws -> Data? {
        guard !pending.isEmpty else { return nil }
        var length = prefix.count + suffix
        if kind == .track {
            guard prefix.count == 32, pending.first == 0 else { throw Invalid.length }
            if pending.count < 2 { return nil }
            let count = Int(pending.dropFirst().first!) - 38 - prefix.count - 2
            guard (1...128).contains(count) else { throw Invalid.length }
            length = prefix.count + 2 + count
        }
        var expected = try header(kind, n, length, remote: true) + prefix
        if kind == .track { expected += V.be(UInt16(length-34)) }
        let k = min(expected.count, pending.count)
        guard pending.prefix(k) == expected.prefix(k) else { throw Invalid.prefix }
        let frameSize = 40 + length
        if kind == .track, pending.count > expected.count {
            guard pending.prefix(frameSize).dropFirst(expected.count).allSatisfy({ (33...126).contains($0) })
            else { throw Invalid.format }
        }
        if waiting {
            guard pending.count <= frameSize else { throw Invalid.sequence }
            return nil
        }
        guard pending.count >= frameSize else { return nil }
        let value = Data(pending.prefix(frameSize).dropFirst(expected.count))
        pending.removeFirst(frameSize)
        return value
    }
}
