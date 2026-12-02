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

struct DeviceIdentity {
    #if targetEnvironment(simulator)
    static let label = "Simulator software key"
    #else
    static let label = "Secure Enclave · Face ID"
    #endif

    private let installationID: String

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
        guard let data = try read("session") else { return nil }
        return try JSONDecoder().decode(Enrollment.self, from: data)
    }

    func save(_ enrollment: Enrollment) throws {
        try write(JSONEncoder().encode(enrollment), as: "session")
    }

    func registrationSession() throws -> String {
        if let existing = try read("registration") {
            return String(decoding: existing, as: UTF8.self)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard result == errSecSuccess else { throw IdentityError.storage }
        let session = bytes.map { String(format: "%02x", $0) }.joined()
        try write(Data(session.utf8), as: "registration")
        return session
    }

    func publicKey() throws -> Data {
        let existing = try read("signing")
        #if targetEnvironment(simulator)
        let key = try existing.map { try P256.Signing.PrivateKey(rawRepresentation: $0) }
            ?? P256.Signing.PrivateKey()
        if existing == nil { try write(key.rawRepresentation, as: "signing") }
        #else
        _ = try faceIDContext()
        let key: SecureEnclave.P256.Signing.PrivateKey
        if let existing {
            key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: existing)
        } else {
            guard let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                [.privateKeyUsage, .biometryCurrentSet], nil
            ) else { throw IdentityError.keyUnavailable }
            key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            try write(key.dataRepresentation, as: "signing")
        }
        #endif
        return key.publicKey.derRepresentation
    }

    #if DEBUG
    func signingFingerprint() -> String? {
        guard let data = try? read("signing") else { return nil }
        #if targetEnvironment(simulator)
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: data) else { return nil }
        #else
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        guard let key = try? SecureEnclave.P256.Signing.PrivateKey(
            dataRepresentation: data, authenticationContext: context
        ) else { return nil }
        #endif
        return Self.fingerprint(for: key.publicKey.derRepresentation)
    }

    static func fingerprint(for publicKey: Data) -> String {
        SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
    #endif

    func sign(_ payload: String) async throws -> Data {
        guard let keyData = try read("signing") else { throw IdentityError.keyUnavailable }
        let data = Data(payload.utf8)
        #if targetEnvironment(simulator)
        let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
        return try key.signature(for: data).derRepresentation
        #else
        let context = try faceIDContext()
        defer { context.invalidate() }
        do {
            let confirmed = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: "Approve this SecureCom call."
            )
            guard confirmed else { throw IdentityError.canceled }
            let key = try SecureEnclave.P256.Signing.PrivateKey(
                dataRepresentation: keyData, authenticationContext: context
            )
            return try key.signature(for: data).derRepresentation
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback:
                throw IdentityError.canceled
            default:
                throw IdentityError.faceIDRequired
            }
        }
        #endif
    }

    #if !targetEnvironment(simulator)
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
