import CryptoKit
import Foundation

// A single disposable endpoint driven by the local Node fixture over pipes.
// Only synthetic public records and TLS wire bytes are exchanged. No app imports.
@main
struct Endpoint {
    typealias Stop = ApprovalFixture.Stop
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data("Fixture endpoint stopped\n".utf8)); exit(1) }
    }

    static func run() async throws {
        guard CommandLine.arguments.count == 3, let slot = UInt8(CommandLine.arguments[1]),
              let initiator = UInt8(CommandLine.arguments[2]), (1...2).contains(slot),
              (1...2).contains(initiator) else { throw Stop.invalid }
        let owner = try PeerHarness()
        defer { owner.close() }
        let fixture = try await ApprovalFixture.exchange(slot:slot, initiator:initiator, spki:owner.spki,
                                                         approval:"http://127.0.0.1:8787", origin:"ws://127.0.0.1:7880")
        try owner.start(fixture.binding)
        for _ in 0..<512 {
            let cmd = try ApprovalFixture.input()
            switch cmd {
            case "end":
                guard owner.stage == .matched else { throw Stop.invalid }
                ApprovalFixture.send("done")
                return
            case "step": break
            case "grant": try owner.startGeneration()
            default:
                guard let wire = Data(base64Encoded: cmd), !wire.isEmpty,
                      wire.count <= 8192, wire.base64EncodedString() == cmd else { throw Stop.invalid }
                try owner.receive(wire)
            }
            if owner.stage == .connecting { try owner.step() }
            if owner.stage == .verified { try owner.confirm() }
            if owner.stage != .connecting { try owner.process() }
            while true {
                let bytes = try owner.drain(limit: 1024)
                if bytes.isEmpty { break }
                ApprovalFixture.send(bytes.base64EncodedString())
            }
            ApprovalFixture.send("." + String(describing: owner.stage))
        }
        throw Stop.invalid
    }
}
