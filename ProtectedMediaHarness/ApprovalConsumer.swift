#if !targetEnvironment(simulator)
#error("Only disposable simulator credentials are permitted")
#endif
import CryptoKit
import Foundation
import SecureMedia

// No package implementation sources, testable imports, app project, SDK
// modules or fixture signer. Node independently encodes and verifies each
// approval. The only private keys are ephemeral and confined to this process.
@main @MainActor
private enum ApprovalConsumer {
    enum Failure: Error { case input, unexpectedlyAccepted, signing, audio, channel, closing }
    static let now: UInt64 = 1_800_000_000_000

    // No installed Keychain or UserDefaults access from this executable.
    private final class TemporaryPair: PeerStorage {
        var veto: String?
        private var values: [PeerItem: Data] = [:]
        func read(_ item: PeerItem) throws -> Data? { values[item] }
        func write(_ data: Data, to item: PeerItem) throws { values[item] = data }
    }

    static func send(_ data: Data) {
        FileHandle.standardOutput.write(Data((data.base64EncodedString() + "\n").utf8))
    }

    static func read() throws -> Data {
        guard let text = readLine(), text.utf8.count <= 16_384 else { throw Failure.input }
        return Data(text.utf8)
    }

    static func off(_ output: ProtectedAudioCall.Output) throws {
        guard output.generation == 0, !output.inputAdmitted, !output.playoutAdmitted, output.encoded == 0,
              output.submitted == 0, output.sealed == 0, output.sent == 0, output.received == 0,
              output.probes == 0, output.inserted == 0, output.end == nil else { throw Failure.audio }
    }

    static func refuse(_ operation: () async throws -> Void) async throws {
        do { try await operation() } catch { return }
        throw Failure.unexpectedlyAccepted
    }

    // The independent byte fixture supplies a fixed profile. The real HTTP
    // fixture provisions an ephemeral loopback service and disposable sessions.
    private struct ServiceSetup: Decodable {
        let approvalPort, mediaPort: Int
        let sessions: [String]
        let pair: Data

        func client(_ index: Int, profile: CallDeployment) throws -> V3Transport {
            guard sessions.count == 2, let url = URL(string: profile.approval) else { throw Failure.input }
            let enrollment = Enrollment(person: index == 0 ? .john : .mark, server: url,
                                        session: sessions[index], ecdsaEnrolled: false)
            return try V3Transport(profile: profile, enrollment: enrollment)
        }
    }

    static func run(_ selected: CallDeployment?, _ initiator: UInt8, _ first: Int) async throws {
        let owners = try [ProtectedAudioCall(), ProtectedAudioCall()]
        let keys = try [MLDSA65.PrivateKey(), MLDSA65.PrivateKey()]
        let devices = keys.map { $0.publicKey.rawRepresentation }
        for item in devices + owners.map(\.publicKey) { send(item) }
        let setup = selected == nil ? try JSONDecoder().decode(ServiceSetup.self, from: read()) : nil
        guard let profile = selected ?? setup.flatMap({
            CallDeployment(approvalPort: $0.approvalPort, mediaPort: $0.mediaPort)
        }) else { throw Failure.input }
        let clients = try setup.map { config in try [0,1].map { try config.client($0, profile: profile) } }
        func exchange(_ route: V3Request, as index: Int) async throws -> V3Reply {
            if let clients {
                let result = try await clients[index].send(route)
                if case .view = result.reply, result.version == nil { throw Failure.input }
                return result.reply
            }
            send(try route.body())
            return try route.decode(read(), profile: profile)
        }
        guard case .directory(let directory) = try await exchange(.directory, as: 0) else { throw Failure.input }
        let pair = try setup?.pair ?? JSONDecoder().decode(Data.self, from: read())
        var verified: [VerifiedPeer] = []
        var stores: [VerifiedPeerStore] = []
        for index in [0,1] {
            let store = VerifiedPeerStore(profile: profile, storage: TemporaryPair(), invalidate: {})
            let identity = PeerIdentity(installation: UUID().uuidString, person: index == 0 ? .john : .mark,
                                        origin: profile.approval, publicKey: devices[index])
            let review = PeerVerification(store: store, identity: { identity }, directory: { directory }, idle: { true })
            await review.start()
            let reference = pair.map { String(format: "%02X", $0) }.joined()
            guard review.groups.count == 16, review.groups.joined() == reference else { throw Failure.input }
            for group in 0..<16 { review.toggle(group) }
            await review.confirm()
            guard let peer = review.verified, peer.compared == pair, peer.devices == devices else { throw Failure.input }
            verified.append(peer)
            stores.append(store)
        }
        guard case .view(let initial) = try await exchange(.call, as: Int(initiator)-1), let frozen = initial.descriptor,
              frozen.initiatorSlot == initiator, initial.acceptedSlots.isEmpty else { throw Failure.input }
        let call = frozen.callID
        let descriptors = try [0, 1].map { index in
            try CallDescriptor(expectedApproval: profile.approval, expectedMedia: profile.media,
                approvalOrigin: directory.approvalOrigin, mediaOrigin: directory.mediaOrigin, id: call,
                initiator: frozen.initiatorSlot, participants: frozen.participants, devices: verified[index].devices,
                ownSlot: UInt8(index + 1), ownKey: devices[index], compared: verified[index].compared)
        }
        var challenges: [V3Challenge] = []
        for index in [0,1] {
            guard case .challenge(let c) = try await exchange(
                .challenge(callID: call, spki: owners[index].publicKey), as: index) else { throw Failure.input }
            challenges.append(c)
        }
        func receipt(_ index: Int) async throws -> Data {
            let route = V3Request.approvalRecord(callID: call, slot: UInt8(index + 1))
            guard case .record(let entry) = try await exchange(route, as: 1-index),
                  entry.spki == owners[index].publicKey, entry.challengeID == challenges[index].challengeID
            else { throw Failure.input }
            return entry.wire
        }
        var envelopes = [Data](repeating: Data(), count: 2)
        var originals = envelopes
        var wait: UInt64 = 0, lease: UInt64 = 0
        let observed = ContinuousClock.now
        for index in [first-1, 2-first] {
            let owner = owners[index]
            let descriptor = descriptors[index]
            let challenge = challenges[index]
            func validate(_ target: ProtectedAudioCall, _ id: String, _ nonce: Data,
                          _ payload: String, _ time: UInt64) async throws -> String {
                try await target.approval(for: descriptor, challengeID: id, issuedAt: challenge.issuedAt,
                    expires: challenge.expires, nonce: nonce, payload: payload, now: time)
            }
            let id = challenge.challengeID, nonce = challenge.nonce, message = challenge.payload
            try await refuse { _ = try await validate(owners[1-index], id, nonce, message, now) }
            try await refuse { _ = try await validate(owner, challenges[1-index].challengeID, nonce, message, now) }
            try await refuse { _ = try await validate(owner, id, Data(repeating: 9,count: 32), message, now) }
            try await refuse { _ = try await validate(owner, id, nonce, message + "\n", now) }
            try await refuse { _ = try await validate(owner, id, nonce, message, challenge.expires) }
            try await refuse { _ = try await validate(owner, id, nonce, message, challenge.issuedAt - 5001) }
            try await refuse {
                var other = devices
                other[1-index][0] ^= 1
                _ = try CallDescriptor(expectedApproval: profile.approval, expectedMedia: profile.media,
                    approvalOrigin: directory.approvalOrigin, mediaOrigin: profile.media, id: call, initiator: initiator,
                    participants: frozen.participants, devices: other, ownSlot: UInt8(index+1),
                    ownKey: devices[index], compared: pair)
            }
            var checks = 0, prompts = 0, signatures = 0
            let attempt = ApprovalAuthorization(challenge: challenge, publicKey: owner.publicKey,
                                               ownKey: devices[index], now: { now })
            let store = stores[index], peer = verified[index]
            try await attempt.perform(check: {
                guard case .verified(let current) = try store.review(identity: peer.identity, directory: directory),
                      current == peer else { throw Failure.input }
            }, refresh: { await Task.yield() }, prepare: { c, time in
                checks += 1
                let message = try await validate(owner, c.challengeID, c.nonce, c.payload, time)
                return .init(callID: frozen.callID, publicKey: owner.publicKey, payload: message)
            }, sign: { text, before in
                prompts += 1
                await Task.yield()
                try await before()
                signatures += 1
                return ApprovalSignatures(mlDsa: try keys[index].signature(for: Data(text.utf8)), ecdsa: nil)
            }, submit: { signed in
                send(Data(signed.challenge.payload.utf8))
                send(signed.signatures.mlDsa)
                send(signed.envelope)
                let route = V3Request.approve(callID: call, challengeID: id, signature: signed.signatures.mlDsa,
                                             optional: signed.signatures.ecdsa)
                guard case .view(let reply) = try await exchange(route, as: index), reply.descriptor == frozen else { throw Failure.input }
                if index == first - 1 {
                    guard reply.acceptedSlots == [UInt8(first)], !reply.state.roomAccess,
                          let remaining = reply.state.approvalRemainingMs else { throw Failure.input }
                    wait = UInt64(remaining)
                } else {
                    guard reply.acceptedSlots == [1,2], reply.state.roomAccess,
                          let remaining = reply.state.audioLeaseRemainingMs else { throw Failure.input }
                    lease = UInt64(remaining)
                }
            })
            guard let submitted = attempt.submitted, checks == 3, prompts == 1, signatures == 1
            else { throw Failure.signing }
            envelopes[index] = submitted.envelope
            originals[index] = try await receipt(index)
            try await refuse { _ = try V3Request.state().decode(originals[index], profile: profile) }
        }
        let records = try await [receipt(0), receipt(1)]
        guard records == originals else { throw Failure.input }
        var flights: [(Int, Data)] = []
        var accepted = Set<Int>()
        func process(_ output: ProtectedAudioCall.Output, _ index: Int) throws {
            try off(output)
            if output.phase == .accepted { accepted.insert(index) }
            for chunk in output.wire { flights.append((1-index, chunk)) }
        }
        for index in [0,1] {
            func consent(_ slots: [UInt8], _ submitted: Data, _ pair: [Data]) throws -> CallConsent {
                try CallConsent(descriptor: descriptors[index], acceptedSlots: slots, records: pair, submitted: submitted,
                                now: now, waitRemaining: wait, leaseRemaining: lease, observedAt: observed)
            }
            try await refuse { _ = try consent([1], envelopes[index], [records[0]]) }
            try await refuse { _ = try consent([1,2], envelopes[1-index], records) }
            try await refuse { _ = try consent([1,2], envelopes[index], records.reversed()) }
            var changed = envelopes[index]
            changed[230] ^= 1
            try await refuse { _ = try consent([1,2], changed, records) }
            let good = try consent([1,2], envelopes[index], records)
            try process(await owners[index].advance(.start(good)), index)
        }
        var sequences = [UInt32](repeating: 0, count: 2)
        for _ in 0..<128 {
            if flights.isEmpty { break }
            let (recipient, chunk) = flights.removeFirst()
            let sender = 1 - recipient
            var remaining = chunk
            while !remaining.isEmpty {
                let portion = Data(remaining.prefix(8192))
                remaining.removeFirst(portion.count)
                let after = sequences[sender], next = after + 1
                send(Data([UInt8(sender + 1)]))
                let push = V3Request.relayPush(callID: call, seq: next, data: portion)
                let pull = V3Request.relayPull(callID: call, after: after)
                // Model loss of the first response in each direction. Deliver
                // to the protected owner only once, after both retries agree.
                for _ in 0..<(clients != nil && after == 0 ? 2 : 1) {
                    guard case .acceptedThrough(let ack) = try await exchange(push, as: sender),
                          case .chunk(let seq, let bytes) = try await exchange(pull, as: recipient),
                          ack == next, seq == next, bytes == portion else { throw Failure.channel }
                }
                let seq = next, bytes = portion
                sequences[sender] = seq
                try process(await owners[recipient].advance(.wire(bytes)), recipient)
            }
        }
        guard flights.isEmpty, accepted.count == 2, sequences.allSatisfy({ $0 > 0 }) else { throw Failure.channel }
        send(Data([0]))
        if clients != nil {
            // Keep the service alive until the independent reader has checked
            // both stored records and the original signed bytes.
            guard try read() == Data("true".utf8),
                  case .view(let ended) = try await exchange(.hangup(callID: call, action: .cancel), as: 0),
                  ended.state.ended, !ended.state.roomAccess, ended.descriptor == nil,
                  case .view(let peer) = try await exchange(.state(callID: call), as: 1),
                  peer.state.ended, !peer.state.roomAccess, peer.descriptor == nil else { throw Failure.input }
        }
        for owner in owners {
            guard await owner.close() else { throw Failure.closing }
        }
        send(Data("accepted-off".utf8))
    }

    private static func transportChecks() async throws {
        let config = try JSONDecoder().decode(ServiceSetup.self, from: read())
        guard let profile = CallDeployment(approvalPort: config.approvalPort, mediaPort: config.mediaPort)
        else { throw Failure.input }
        let client = try config.client(0, profile: profile)
        // Independently enumerate expected results for each of the two HTTP
        // framing modes. Never accept an unversioned state or a redirect.
        for _ in 0..<2 {
            let expected: [V3Error?] = [nil, nil, .size, .encoding, .invalid, .invalid, .incompatible,
                                        .invalid, .encoding, .encoding, .response(302), .response(409),
                                        .response(429, retryAfterSeconds: 10), .response(503, retryAfterSeconds: 1),
                                        .encoding]
            for outcome in expected {
                do {
                    guard case .view(let view) = try await client.send(.state()).reply, outcome == nil,
                          view.state.callID == nil, !view.state.roomAccess else { throw Failure.unexpectedlyAccepted }
                } catch let error as V3Error {
                    guard outcome == error else { throw Failure.input }
                }
            }
        }
        // The loopback server holds every request until all seven arrive.
        // Keep End, read and watch capacity while both relay directions wait.
        let call = UUID().uuidString.lowercased()
        try await withThrowingTaskGroup(of: Void.self) { group in
            let routes: [V3Request] = [.relayPull(callID: call, after: 0),
                                       .relayPush(callID: call, seq: 1, data: Data([1])),
                                       .state(callID: call), .approvalRecord(callID: call, slot: 2),
                                       .hangup(callID: call, action: .cancel)]
            for route in routes {
                group.addTask {
                    do {
                        _ = try await client.send(route)
                        throw Failure.unexpectedlyAccepted
                    } catch let error as V3Error {
                        guard error == .response(409) else { throw Failure.input }
                    }
                }
            }
            group.addTask { try await client.wait(.changes(UUID().uuidString.lowercased())) }
            group.addTask { try await client.wait(.presence(UUID().uuidString.lowercased())) }
            try await group.waitForAll()
        }
        send(Data("transport-ok".utf8))
    }

    static func main() async {
        do {
            if CommandLine.arguments.dropFirst() == ["--service"] {
                for _ in 0..<2 {
                    for initiator: UInt8 in [1, 2] {
                        for first in [1, 2] { try await run(nil, initiator, first) }
                    }
                }
                try await transportChecks()
                return
            }
            guard let isolated = CallDeployment(approvalPort: 49120, mediaPort: 49220) else { throw Failure.input }
            for profile in [CallDeployment.standard, .iphone17, isolated] {
                for initiator: UInt8 in [1, 2] {
                    for first in [1, 2] { try await run(profile, initiator, first) }
                }
            }
        } catch {
            FileHandle.standardError.write(Data("Isolated approval check failed\n".utf8))
            exit(1)
        }
    }
}
