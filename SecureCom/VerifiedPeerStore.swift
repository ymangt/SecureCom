import CryptoKit
import Foundation
import LocalAuthentication
import Security

nonisolated struct PeerIdentity: Equatable, Sendable {
    let installation: String
    let person: Person
    let origin: String
    let publicKey: Data
}

nonisolated struct PeerDirectory: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var slot: UInt8
        var mlDsaPublicKey: Data
    }

    var approvalOrigin: String
    var mediaOrigin: String
    var entries: [Entry]
}

/// A comparison is displayable. Only a checked Keychain record can produce a
/// VerifiedPeer. Neither contains a bearer, private key or signing operation.
nonisolated struct PairComparison: Equatable {
    let identity: PeerIdentity
    let profile: CallDeployment
    let devices: [Data]
    let digest: Data
    fileprivate struct Checkpoint: Equatable {
        let receipt: Data?
        let veto: String?
    }
    fileprivate var checkpoint: Checkpoint?

    var groups: [String] {
        stride(from: 0, to: digest.count, by: 2).map {
            String(format: "%02X%02X", digest[$0], digest[$0 + 1])
        }
    }

    fileprivate init?(identity: PeerIdentity, profile: CallDeployment, directory: PeerDirectory) throws {
        let entries = directory.entries
        let localSlot: UInt8 = identity.person == .john ? 1 : 2
        guard UUID(uuidString: identity.installation) != nil,
              profile.matches(approval: identity.origin, media: profile.media),
              profile.matches(approval: directory.approvalOrigin, media: directory.mediaOrigin),
              entries.map(\.slot) == [1, 2] || entries.map(\.slot) == [localSlot],
              entries.first(where: { $0.slot == localSlot })?.mlDsaPublicKey == identity.publicKey
        else { throw IdentityError.invalidBinding }
        for entry in entries {
            let raw = entry.mlDsaPublicKey
            guard raw.count == 1952, (try? MLDSA65.PublicKey(rawRepresentation: raw)) != nil
            else { throw IdentityError.invalidBinding }
        }
        if entries.count == 1 { return nil }
        guard entries[0].mlDsaPublicKey != entries[1].mlDsaPublicKey else { throw IdentityError.invalidBinding }
        self.identity = identity
        self.profile = profile
        devices = entries.map(\.mlDsaPublicKey)

        // L(x) is a two-octet network-order byte length followed by x. The
        // validated origins and fixed-size keys always fit that length.
        func field(_ bytes: Data) -> Data {
            withUnsafeBytes(of: UInt16(bytes.count).bigEndian) { Data($0) } + bytes
        }
        let domain = field(Data(profile.approval.utf8)) + field(Data(profile.media.utf8))
        var pair = field(Data("SecureCom pair v1".utf8)) + field(domain)
        for entry in entries {
            pair.append(entry.slot)
            pair += field(entry.mlDsaPublicKey)
        }
        digest = Data(SHA256.hash(data: pair))
    }
}

nonisolated struct VerifiedPeer: Equatable {
    let identity: PeerIdentity
    let profile: CallDeployment
    let devices: [Data]
    let compared: Data
    // Equality binds an approval to this local verification, even if the
    // same safety number is verified again after an intervening mismatch.
    // The revision is never displayed, signed or sent to the service.
    private let revision: UUID

    fileprivate init(_ pair: PairComparison, revision: UUID) {
        identity = pair.identity
        profile = pair.profile
        devices = pair.devices
        compared = pair.digest
        self.revision = revision
    }
}

enum PeerItem: String { case record = "pin-v1", receipt = "commit-v1" }

@MainActor
protocol PeerStorage: AnyObject {
    var veto: String? { get set }
    func read(_ item: PeerItem) throws -> Data?
    func write(_ data: Data, to item: PeerItem) throws
}

@MainActor
final class KeychainPeers: PeerStorage {
    private let service: String
    private let defaults: UserDefaults

    init(service: String = "com.ymangt.SecureCom.verified-peer", defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
    }

    // Negative-only latch in case a mismatch occurs while the Keychain is
    // locked. Removing it can never manufacture a valid record or receipt.
    var veto: String? {
        get {
            guard let value = defaults.object(forKey: service + ".blocked") else { return nil }
            return value as? String ?? "invalid"
        }
        set { defaults.set(newValue, forKey: service + ".blocked") }
    }

    private func query(_ item: PeerItem) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: item.rawValue,
         kSecAttrSynchronizable as String: false]
    }

    func read(_ item: PeerItem) throws -> Data? {
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        var attributes = query(item)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return try DeviceIdentity.readItem(attributes, context: context)
    }

    func write(_ data: Data, to item: PeerItem) throws {
        let match = query(item)
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        switch SecItemUpdate(match as CFDictionary, values as CFDictionary) {
        case errSecSuccess: return
        case errSecItemNotFound:
            let attributes = match.merging(values) { _, new in new }
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw IdentityError.storage }
        default: throw IdentityError.storage
        }
    }
}

@MainActor
final class VerifiedPeerStore {
    enum Review {
        case waiting, mismatch
        case compare(PairComparison, warning: Bool)
        case verified(VerifiedPeer)
    }

    private struct Pin: Codable, Equatable {
        let version: Int
        let revision: UUID
        let installation: String
        let person: Person
        let enrollmentOrigin, approval, media: String
        let localHash, peerKey, comparison: Data

        init(_ pair: PairComparison, revision: UUID) {
            version = 1
            self.revision = revision
            installation = pair.identity.installation
            person = pair.identity.person
            enrollmentOrigin = pair.identity.origin
            approval = pair.profile.approval
            media = pair.profile.media
            localHash = Data(SHA256.hash(data: pair.identity.publicKey))
            peerKey = pair.devices[person == .john ? 1 : 0]
            comparison = pair.digest
        }
    }

    let profile: CallDeployment
    private let storage: any PeerStorage
    private let invalidate: () -> Void

    init(profile: CallDeployment, storage: (any PeerStorage)? = nil, invalidate: @escaping () -> Void) {
        self.profile = profile
        self.storage = storage ?? KeychainPeers()
        self.invalidate = invalidate
    }

    var warning: Bool { storage.veto != nil }

    private func checkpoint() throws -> PairComparison.Checkpoint {
        try .init(receipt: storage.read(.receipt), veto: storage.veto)
    }

    // Rotate the veto before touching Keychain. Another window may already
    // have an older warning, and the device can lock before we write.
    private func block() throws {
        let id = UUID().uuidString
        storage.veto = id
        let pending = Data(id.utf8)
        try storage.write(pending, to: .receipt)
        guard try storage.read(.receipt) == pending else { throw IdentityError.storage }
    }

    func mismatch() throws {
        invalidate()
        try block()
    }

    /// Re-evaluate on each directory refresh, including during a call. The
    /// invalidation callback must revoke local authority before any new work.
    func review(identity: PeerIdentity, directory: PeerDirectory, comparing previous: PairComparison? = nil) throws -> Review {
        let pair: PairComparison?
        do {
            pair = try PairComparison(identity: identity, profile: profile, directory: directory)
        } catch {
            try mismatch()
            return .mismatch
        }
        let snapshot: PairComparison.Checkpoint
        let record: Data?
        do {
            snapshot = try checkpoint()
            record = try storage.read(.record)
        } catch {
            invalidate()
            throw error
        }
        let empty = snapshot.receipt == nil && record == nil && !warning
        guard var pair else {
            if empty && previous == nil { return .waiting }
            try mismatch()
            return .mismatch
        }
        pair.checkpoint = snapshot
        if let previous, previous != pair {
            try mismatch()
            pair.checkpoint = try checkpoint()
            return .compare(pair, warning: true)
        }
        if empty { return .compare(pair, warning: false) }
        if !warning, let record, snapshot.receipt == Data(SHA256.hash(data: record)),
           let pin = try? JSONDecoder().decode(Pin.self, from: record),
           pin == Pin(pair, revision: pin.revision) {
            return .verified(VerifiedPeer(pair, revision: pin.revision))
        }
        if snapshot.veto == nil || snapshot.receipt != snapshot.veto.map({ Data($0.utf8) }) {
            try mismatch()
            pair.checkpoint = try checkpoint()
        }
        return .compare(pair, warning: true)
    }

    // First revoke the old receipt. A new receipt commits only this exact
    // revision after a successful read-back. A stale pin alone cannot roll
    // back a comparison. Complete rollback of all local state is out of scope.
    func save(_ pair: PairComparison, checked: Set<Int>) throws -> VerifiedPeer {
        guard checked == Set(0..<16), pair.profile == profile,
              try checkpoint() == pair.checkpoint else { throw IdentityError.invalidBinding }
        let pin = Pin(pair, revision: UUID())
        let record = try JSONEncoder().encode(pin)
        let receipt = Data(SHA256.hash(data: record))
        try block()
        try storage.write(record, to: .record)
        guard let readback = try storage.read(.record), readback == record,
              try JSONDecoder().decode(Pin.self, from: readback) == pin else { throw IdentityError.storage }
        try storage.write(receipt, to: .receipt)
        guard try storage.read(.receipt) == receipt, try storage.read(.record) == record
        else { throw IdentityError.storage }
        storage.veto = nil
        return VerifiedPeer(pair, revision: pin.revision)
    }
}
