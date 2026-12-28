import Foundation
import SecureMedia

nonisolated struct CallBinding: Sendable {
    let descriptor: V3Descriptor
    let peer: VerifiedPeer
    var id: String { descriptor.callID }
    var slot: UInt8 { peer.identity.person == .john ? 1 : 2 }
}

/// A narrower interface than the SDK. Nothing reachable via an approval
/// operation can request a media grant, start a room, or open the microphone.
nonisolated protocol HandshakeOwner: Sendable {
    var publicKey: Data { get }
    func prepare(_ challenge: V3Challenge, now: UInt64) async throws -> ApprovalAuthorization.Prepared
    func verify(_ records: [V3Record], submitted: Data, deadline: ContinuousClock.Instant) async throws
    func advance(_ event: HandshakeEvent) async throws -> HandshakeStep
    func revoke()
    func close() async -> Bool
}

nonisolated enum HandshakeEvent: Sendable {
    case start, wire(Data), poll, endOfStream
}

nonisolated struct HandshakeStep: Sendable {
    enum Stage: Sendable { case negotiating, confirming, accepted, ended }
    let stage: Stage
    let outbound: [Data]
}

actor CallHandshake: HandshakeOwner {
    private let descriptor: CallDescriptor
    private let call: ProtectedAudioCall
    private var consent: CallConsent?
    nonisolated var publicKey: Data { call.publicKey }

    init(_ binding: CallBinding, directory: PeerDirectory) throws {
        let peer = binding.peer
        descriptor = try CallDescriptor(
            expectedApproval: peer.profile.approval, expectedMedia: peer.profile.media,
            approvalOrigin: directory.approvalOrigin, mediaOrigin: directory.mediaOrigin,
            id: binding.id, initiator: binding.descriptor.initiatorSlot,
            participants: binding.descriptor.participants, devices: peer.devices,
            ownSlot: binding.slot, ownKey: peer.identity.publicKey, compared: peer.compared
        )
        call = try ProtectedAudioCall()
    }

    func prepare(_ challenge: V3Challenge, now: UInt64) async throws -> ApprovalAuthorization.Prepared {
        let payload = try await call.approval(for: descriptor, challengeID: challenge.challengeID,
                                              issuedAt: challenge.issuedAt, expires: challenge.expires,
                                              nonce: challenge.nonce, payload: challenge.payload, now: now)
        return .init(callID: challenge.callID, publicKey: call.publicKey, payload: payload)
    }

    func verify(_ records: [V3Record], submitted: Data, deadline: ContinuousClock.Instant) throws {
        let observed = ContinuousClock.now
        let remaining = observed.duration(to: deadline).components
        guard consent == nil, records.map(\.slot) == [1, 2],
              (0...35).contains(remaining.seconds), remaining.attoseconds >= 0 else { throw V3Error.invalid }
        let lease = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
        let first = min(records[0].acceptedAt, records[1].acceptedAt)
        let second = max(records[0].acceptedAt, records[1].acceptedAt)
        guard lease > 0, second - first < 60_000 else { throw V3Error.invalid }
        // The waiting window ended when the second approval arrived. Only
        // the unrenewed, monotonically shortening lease remains available.
        consent = try CallConsent(descriptor: descriptor, acceptedSlots: records.map(\.slot),
                                  records: records.map(\.wire), submitted: submitted,
                                  now: UInt64(Date.now.timeIntervalSince1970 * 1000),
                                  waitRemaining: 60_000 - (second - first), leaseRemaining: UInt64(lease),
                                  observedAt: observed)
    }

    func advance(_ event: HandshakeEvent) async throws -> HandshakeStep {
        let next: ProtectedAudioCall.Event
        switch event {
        case .start:
            guard let consent else { throw V3Error.invalid }
            self.consent = nil
            next = .start(consent)
        case .wire(let bytes): next = .wire(bytes)
        case .poll: next = .poll
        case .endOfStream: next = .endOfStream
        }
        let result = try await call.advance(next)
        guard !result.inputAdmitted, !result.playoutAdmitted,
              [result.encoded, result.submitted, result.droppedBeforePacer, result.sealed, result.sent,
               result.received, result.probes, result.inserted, result.discarded].allSatisfy({ $0 == 0 })
        else { call.revoke(); throw V3Error.invalid }
        let stage: HandshakeStep.Stage
        if result.end != nil {
            stage = .ended
        } else {
            switch result.phase {
            case .handshake: stage = .negotiating
            case .confirming, .accepting: stage = .confirming
            case .accepted: stage = .accepted
            default: call.revoke(); throw V3Error.invalid
            }
        }
        return HandshakeStep(stage: stage, outbound: result.wire)
    }

    nonisolated func revoke() { call.revoke() }

    func close() async -> Bool {
        consent = nil
        return await call.close()
    }
}
