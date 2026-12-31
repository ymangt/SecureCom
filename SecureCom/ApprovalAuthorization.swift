import CryptoKit
import Foundation

nonisolated struct V3Challenge: Equatable, Sendable {
    let callID, challengeID: String
    let issuedAt, expires: UInt64
    let nonce: Data
    let payload: String
}

nonisolated struct ApprovalSignatures: Sendable {
    let mlDsa: Data
    let ecdsa: Data?
}

/// One authorization per attempt. The signer retains the enrollment key.
/// SecureMedia supplies the canonical string through prepare. The driver
/// checks current ownership and pairing through check, including after waits.
@MainActor
final class ApprovalAuthorization {
    enum Refusal: Error { case consumed, stale, mismatch, signature }

    /// Values from the frozen call and the protected owner. Never populate
    /// these from a challenge reply or from the network request being checked.
    nonisolated struct Prepared: Sendable {
        let callID: String
        let publicKey: Data
        let payload: String
    }

    nonisolated struct Submission: Sendable {
        let challenge: V3Challenge
        let signatures: ApprovalSignatures
        let envelope: Data
    }

    private let challenge: V3Challenge
    private let publicKey, ownKey: Data
    private let now: () -> UInt64
    private var claimed = false
    private(set) var submitted: Submission?

    init(challenge: V3Challenge, publicKey: Data, ownKey: Data, now: @escaping () -> UInt64) {
        self.challenge = challenge
        self.publicKey = publicKey
        self.ownKey = ownKey
        self.now = now
    }

    private func fresh() throws -> UInt64 {
        let time = now()
        guard time > 0, time <= 9_007_199_254_740_991,
              challenge.issuedAt > 0, challenge.issuedAt <= time + 5_000,
              challenge.expires == challenge.issuedAt + 60_000,
              challenge.expires <= 9_007_199_254_740_991, time < challenge.expires
        else { throw Refusal.stale }
        return time
    }

    func perform(
        check: @escaping @MainActor () throws -> Void,
        refresh: @escaping @MainActor () async throws -> Void,
        prepare: @escaping @MainActor (V3Challenge, UInt64) async throws -> Prepared,
        sign: @MainActor (String, @MainActor () async throws -> Void) async throws -> ApprovalSignatures,
        submit: @MainActor (Submission) async throws -> Void
    ) async throws {
        guard !claimed else { throw Refusal.consumed }
        claimed = true
        try V3Codec.spki(publicKey)
        try V3Codec.distinct(challenge.callID, challenge.challengeID)
        guard challenge.payload.utf8.count == 224,
              challenge.nonce.count == 32, let local = try? MLDSA65.PublicKey(rawRepresentation: ownKey)
        else { throw Refusal.mismatch }

        func validate() async throws {
            try Task.checkCancellation()
            try check()
            let canonical = try await prepare(challenge, fresh())
            try Task.checkCancellation()
            try check()
            _ = try fresh()
            guard canonical.callID == challenge.callID, canonical.publicKey == publicKey,
                  canonical.payload.utf8.elementsEqual(challenge.payload.utf8) else { throw Refusal.mismatch }
        }

        try await validate()
        var entered = false, passed = false
        let signatures = try await sign(challenge.payload) {
            guard !entered else { throw Refusal.consumed }
            entered = true
            try Task.checkCancellation()
            try check()
            try await refresh()
            try await validate()
            passed = true
        }
        guard passed else { throw Refusal.signature }
        try Task.checkCancellation()
        try check()
        let envelope = try await Self.verify(signatures.mlDsa, for: Data(challenge.payload.utf8),
                                             key: local, spki: publicKey)
        let signed = Submission(challenge: challenge, signatures: signatures, envelope: envelope)
        try await validate()
        submitted = signed
        try await submit(signed)
        try Task.checkCancellation()
        try check()
    }

    // Only public material crosses the actor boundary. Recheck the attempt
    // and the exact package message again on return, before submission.
    @concurrent private static func verify(_ signature: Data, for bytes: Data,
                                           key: MLDSA65.PublicKey, spki: Data) async throws -> Data {
        try Task.checkCancellation()
        guard signature.count == 3309,
              key.isValidSignature(signature, for: bytes) else { throw Refusal.signature }
        // A_i contains exactly the mandatory fields. Keep the optional signature
        // separately for the service. All three lengths were checked above.
        var envelope = Data()
        for item in [bytes, signature, spki] {
            withUnsafeBytes(of: UInt16(item.count).bigEndian) { envelope.append(contentsOf: $0) }
            envelope += item
        }
        return envelope
    }
}
