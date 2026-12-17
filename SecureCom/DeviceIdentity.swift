import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum IdentityError: LocalizedError {
    case faceIDRequired, canceled, keyUnavailable, storage
    var errorDescription: String? {
        switch self {
        case .faceIDRequired: "Set up Face ID in Settings to approve calls."
        case .canceled: "Face ID approval canceled."
        case .keyUnavailable: "This installation’s signing key is unavailable."
        case .storage: "Secure installation storage is unavailable."
        }
    }
}

struct ApprovalSignatures {
    let mlDsa: Data
    let ecdsa: Data?
}

@MainActor
protocol CallIdentity {
    func enrollment() throws -> Enrollment?
    func save(_ enrollment: Enrollment) throws
    func registrationSession() throws -> String
    func mlDsaPublicKey() throws -> Data
    func ecdsaPublicKey() throws -> Data
    func sign(_ payload: String, includeECDSA: Bool,
              beforeSigning: @MainActor () async throws -> Void, record: (String, Duration) -> Void) async throws -> ApprovalSignatures
    #if DEBUG
    func signingFingerprint() -> String?
    #endif
}

struct DeviceIdentity: CallIdentity {
    #if targetEnvironment(simulator)
    static let label = "Simulator software keys"
    #else
    static let label = "Secure Enclave · Face ID"
    #endif

    private let installationID: String
    private let mlDsaAccount = "mldsa65-signing"
    private let ecdsaAccount = "signing"

    init() {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "installation.id") {
            installationID = existing
        } else {
            installationID = UUID().uuidString
            defaults.set(installationID, forKey: "installation.id")
        }
    }

    func enrollment() throws -> Enrollment? {
        guard let data = try read("approval-v2-session") else { return nil }
        return try JSONDecoder().decode(Enrollment.self, from: data)
    }

    func save(_ enrollment: Enrollment) throws {
        try write(JSONEncoder().encode(enrollment), as: "approval-v2-session")
    }

    func registrationSession() throws -> String {
        if let existing = try read("approval-v2-registration") {
            return String(decoding: existing, as: UTF8.self)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard result == errSecSuccess else { throw IdentityError.storage }
        let session = bytes.map { String(format: "%02x", $0) }.joined()
        try write(Data(session.utf8), as: "approval-v2-registration")
        return session
    }

    func mlDsaPublicKey() throws -> Data {
        let existing = try read(mlDsaAccount)
        #if targetEnvironment(simulator)
        if let existing {
            return try MLDSA65.PrivateKey(seedRepresentation: existing, publicKey: nil).publicKey.rawRepresentation
        }
        let key = try MLDSA65.PrivateKey()
        try write(key.seedRepresentation, as: mlDsaAccount)
        #else
        _ = try faceIDContext()
        if let existing {
            return try SecureEnclave.MLDSA65.PrivateKey(dataRepresentation: existing).publicKey.rawRepresentation
        }
        let key = try SecureEnclave.MLDSA65.PrivateKey(accessControl: signingAccess())
        try write(key.dataRepresentation, as: mlDsaAccount)
        #endif
        return key.publicKey.rawRepresentation
    }

    func ecdsaPublicKey() throws -> Data {
        let existing = try read(ecdsaAccount)
        #if targetEnvironment(simulator)
        let key = try existing.map { try P256.Signing.PrivateKey(rawRepresentation: $0) }
            ?? P256.Signing.PrivateKey()
        if existing == nil { try write(key.rawRepresentation, as: ecdsaAccount) }
        #else
        let key: SecureEnclave.P256.Signing.PrivateKey
        if let existing {
            key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: existing)
        } else {
            key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: signingAccess())
            try write(key.dataRepresentation, as: ecdsaAccount)
        }
        #endif
        return key.publicKey.derRepresentation
    }

    #if DEBUG
    func signingFingerprint() -> String? {
        guard let data = try? read(mlDsaAccount) else { return nil }
        #if targetEnvironment(simulator)
        guard let key = try? MLDSA65.PrivateKey(seedRepresentation: data, publicKey: nil) else { return nil }
        #else
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        guard let key = try? SecureEnclave.MLDSA65.PrivateKey(
            dataRepresentation: data, authenticationContext: context
        ) else { return nil }
        #endif
        return Self.fingerprint(for: key.publicKey.rawRepresentation)
    }

    static func fingerprint(for publicKey: Data) -> String {
        SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
    #endif

    func sign(
        _ payload: String, includeECDSA: Bool,
        beforeSigning: @MainActor () async throws -> Void, record: (String, Duration) -> Void
    ) async throws -> ApprovalSignatures {
        guard let mlDsaData = try read(mlDsaAccount) else { throw IdentityError.keyUnavailable }
        let data = Data(payload.utf8)
        #if targetEnvironment(simulator)
        try await beforeSigning()
        let mlDsa = try measured("ML-DSA-65 sign", record: record) {
            let key = try MLDSA65.PrivateKey(seedRepresentation: mlDsaData, publicKey: nil)
            return try key.signature(for: data)
        }
        let ecdsa = includeECDSA ? try? measured("ECDSA sign", record: record) {
            guard let keyData = try read(ecdsaAccount) else { throw IdentityError.keyUnavailable }
            return try P256.Signing.PrivateKey(rawRepresentation: keyData).signature(for: data).derRepresentation
        } : nil
        #else
        let context = try faceIDContext()
        defer { context.invalidate() }
        try await approveWithFaceID(context, record: record)
        try await beforeSigning()
        let mlDsa = try measured("ML-DSA-65 sign", record: record) {
            let key = try SecureEnclave.MLDSA65.PrivateKey(
                dataRepresentation: mlDsaData, authenticationContext: context
            )
            return try key.signature(for: data)
        }
        let ecdsa = includeECDSA ? try? measured("ECDSA sign", record: record) {
            guard let keyData = try read(ecdsaAccount) else { throw IdentityError.keyUnavailable }
            let key = try SecureEnclave.P256.Signing.PrivateKey(
                dataRepresentation: keyData, authenticationContext: context
            )
            return try key.signature(for: data).derRepresentation
        } : nil
        #endif
        return ApprovalSignatures(mlDsa: mlDsa, ecdsa: ecdsa)
    }

    private func measured<T>(_ label: String, record: (String, Duration) -> Void, _ work: () throws -> T) rethrows -> T {
        let started = ContinuousClock.now
        defer { record(label, started.duration(to: .now)) }
        return try work()
    }

    #if !targetEnvironment(simulator)
    private func signingAccess() throws -> SecAccessControl {
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet], nil
        ) else { throw IdentityError.keyUnavailable }
        return access
    }

    private func approveWithFaceID(_ context: LAContext, record: (String, Duration) -> Void) async throws {
        let started = ContinuousClock.now
        defer { record("Face ID", started.duration(to: .now)) }
        do {
            let confirmed = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "Approve this SecureCom call."
            )
            guard confirmed else { throw IdentityError.canceled }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback:
                throw IdentityError.canceled
            default:
                throw IdentityError.faceIDRequired
            }
        }
    }

    private func faceIDContext() throws -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard SecureEnclave.isAvailable,
              context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              context.biometryType == .faceID else { throw IdentityError.faceIDRequired }
        return context
    }
    #endif

    private func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.ymangt.SecureCom.installation",
         kSecAttrAccount as String: "\(installationID).\(name)"]
    }

    private func read(_ name: String) throws -> Data? {
        var attributes = query(name)
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw IdentityError.storage }
        return data
    }

    private func write(_ data: Data, as name: String) throws {
        var attributes = query(name)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = data
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw IdentityError.storage
        }
    }
}
