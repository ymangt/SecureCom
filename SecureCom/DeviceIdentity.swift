import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum IdentityError: LocalizedError, Equatable {
    case pendingMismatch, legacyPending
    case faceIDRequired, canceled, keyUnavailable, storage
    case invalidBinding, lockedOut, biometryUnavailable, passcodeRequired, unsupportedDevice
    var errorDescription: String? {
        switch self {
        case .pendingMismatch: "Setup is pending. Select the original person and server to retry, or ask the test operator to recover this installation."
        case .legacyPending: "This unfinished setup has no verified destination. Ask the test operator to recover it before continuing."
        case .faceIDRequired: "Set up Face ID in Settings to approve calls."
        case .canceled: "Face ID approval canceled."
        case .keyUnavailable: "The required signing key is missing or invalid. Ask the test operator to restore this enrollment."
        case .storage: "Secure storage is unavailable. Unlock this device and retry."
        case .invalidBinding: "The saved installation cannot be verified. Ask the test operator to restore this enrollment."
        case .lockedOut: "Face ID is locked. Unlock the device with its passcode, then retry Face ID."
        case .biometryUnavailable: "Face ID is unavailable. Check device access and try again."
        case .passcodeRequired: "Set a device passcode and enable Face ID before continuing."
        case .unsupportedDevice: "Use a device with Secure Enclave and Face ID. SecureCom requires ML-DSA-65 signing."
        }
    }

    static func authentication(_ code: LAError.Code) -> Self {
        switch code {
        case .biometryLockout: .lockedOut
        case .biometryNotEnrolled: .faceIDRequired
        case .passcodeNotSet: .passcodeRequired
        case .userCancel, .appCancel, .systemCancel, .userFallback: .canceled
        default: .biometryUnavailable
        }
    }
}

@MainActor
protocol CallIdentity {
    func pairingIdentity() throws -> PeerIdentity?
    func checkEligibility() throws
    func enrollment() throws -> Enrollment?
    func save(_ enrollment: Enrollment) throws
    func registrationSession(server: URL, person: Person) throws -> String
    func mlDsaPublicKey() throws -> Data
    func ecdsaPublicKey() throws -> Data
    func sign(_ payload: String, includeECDSA: Bool,
              beforeSigning: @MainActor () async throws -> Void, record: (String, Duration) -> Void) async throws -> ApprovalSignatures
    #if DEBUG || SC_CAPTURE
    func signingFingerprint() -> String?
    #endif
}

struct DeviceIdentity: CallIdentity {
    #if targetEnvironment(simulator)
    static let label = "Simulator software keys"
    static let requirements = "Simulator testing uses software keys for ML-DSA-65. Face ID is skipped."
    #else
    static let label = "Secure Enclave · Face ID"
    static let requirements = "Calls require iOS or iPadOS 27 or later, Secure Enclave, a passcode and enrolled Face ID for ML-DSA-65 signing."
    #endif

    func checkEligibility() throws {
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.eligibility, .started)
        #endif
        #if !targetEnvironment(simulator)
        let context = try faceIDContext()
        context.invalidate()
        #endif
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.eligibility, .success)
        #endif
    }

    static func requireFaceID(enclave: Bool, type: LABiometryType, available: Bool,
                              error: LAError.Code?) throws {
        guard enclave, type == .faceID || type == .none else { throw IdentityError.unsupportedDevice }
        guard available else { throw IdentityError.authentication(error ?? .biometryNotAvailable) }
        guard type == .faceID else { throw IdentityError.unsupportedDevice }
    }

    private let defaults: UserDefaults
    private let service: String
    private let savedEnrollmentKey = "installation.hasEnrollment"
    private let mlDsaAccount = "mldsa65-signing"
    private let ecdsaAccount = "signing"

    init(defaults: UserDefaults = .standard, service: String = "com.ymangt.SecureCom.installation") {
        self.defaults = defaults
        self.service = service
    }

    private func existingInstallationID() throws -> String? {
        if let existing = defaults.string(forKey: "installation.id") {
            guard UUID(uuidString: existing) != nil else { throw IdentityError.invalidBinding }
            return existing
        }
        // Never silently adopt or orphan items left by an earlier installation.
        guard defaults.object(forKey: "installation.id") == nil,
              !defaults.bool(forKey: savedEnrollmentKey) else { throw IdentityError.invalidBinding }
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecUseAuthenticationContext as String: context]
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecItemNotFound: return nil
        case errSecSuccess: throw IdentityError.invalidBinding
        default: throw IdentityError.storage
        }
    }

    private func installationID() throws -> String {
        if let id = try existingInstallationID() { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "installation.id")
        return id
    }

    func enrollment() throws -> Enrollment? {
        guard let (stored, _) = try loadEnrollment(installation: installationID(), readItem: read) else { return nil }
        defaults.set(true, forKey: savedEnrollmentKey)
        return stored
    }

    /// Never provision, prompt, log, or repair markers during peer comparison.
    /// The registration secret stays inside the enrollment layer.
    func pairingIdentity() throws -> PeerIdentity? {
        guard let installation = try existingInstallationID() else { return nil }
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        func lookup(_ name: String) throws -> Data? {
            let attributes = query(name, installation: installation)
            return try Self.readItem(attributes, context: context)
        }
        guard let (stored, key) = try loadEnrollment(installation: installation, readItem: lookup) else { return nil }
        let raw: Data
        do {
            #if targetEnvironment(simulator)
            raw = try MLDSA65.PrivateKey(seedRepresentation: key, publicKey: nil).publicKey.rawRepresentation
            #else
            raw = try SecureEnclave.MLDSA65.PrivateKey(
                dataRepresentation: key, authenticationContext: context
            ).publicKey.rawRepresentation
            #endif
        } catch is LAError {
            throw IdentityError.storage
        } catch {
            throw IdentityError.keyUnavailable
        }
        return PeerIdentity(installation: installation, person: stored.person,
                            origin: stored.server.absoluteString, publicKey: raw)
    }

    private func loadEnrollment(installation: String, readItem: (String) throws -> Data?) throws -> (Enrollment, Data)? {
        guard let data = try readItem("approval-v2-session") else {
            guard !defaults.bool(forKey: savedEnrollmentKey) else { throw IdentityError.invalidBinding }
            // A pending registration can retry with the original key and session.
            if let pending = try readItem("approval-v2-registration") {
                _ = try registration(pending, installation: installation)
                _ = try checkRequiredKey(readItem)
            }
            return nil
        }
        guard let stored = try? JSONDecoder().decode(Enrollment.self, from: data),
              !stored.session.isEmpty, DeploymentPolicy.allowsApproval(stored.server) else {
            throw IdentityError.invalidBinding
        }
        if let pending = try readItem("approval-v2-registration") {
            // A completed legacy enrollment already contains the origin and participant.
            if pending.count == 64 {
                guard try validatedSession(pending) == stored.session else { throw IdentityError.invalidBinding }
            } else {
                try match(pending, stored, installation: installation)
            }
        }
        return (stored, try checkRequiredKey(readItem))
    }

    private func checkRequiredKey(_ readItem: (String) throws -> Data?) throws -> Data {
        guard let key = try readItem(mlDsaAccount), !key.isEmpty else { throw IdentityError.keyUnavailable }
        #if targetEnvironment(simulator)
        guard (try? MLDSA65.PrivateKey(seedRepresentation: key, publicKey: nil)) != nil else {
            throw IdentityError.keyUnavailable
        }
        #endif
        return key
    }

    private struct RegistrationBinding: Codable {
        let version: Int
        let installation: String
        let origin: String
        let person: Person
        let session: String
    }

    private func registration(_ data: Data, installation: String) throws -> RegistrationBinding {
        if data.count == 64 {
            _ = try validatedSession(data)
            throw IdentityError.legacyPending
        }
        guard let record = try? JSONDecoder().decode(RegistrationBinding.self, from: data),
              record.version == 1, record.installation == installation,
              let server = URL(string: record.origin), DeploymentPolicy.allowsApproval(server),
              server.absoluteString == record.origin else { throw IdentityError.invalidBinding }
        _ = try validatedSession(Data(record.session.utf8))
        return record
    }

    private func match(_ data: Data, _ enrollment: Enrollment, installation: String) throws {
        let record = try registration(data, installation: installation)
        guard record.origin == enrollment.server.absoluteString, record.person == enrollment.person,
              record.session == enrollment.session else { throw IdentityError.invalidBinding }
    }

    func save(_ enrollment: Enrollment) throws {
        guard let pending = try read("approval-v2-registration") else { throw IdentityError.invalidBinding }
        try match(pending, enrollment, installation: installationID())
        try write(JSONEncoder().encode(enrollment), as: "approval-v2-session")
        defaults.set(true, forKey: savedEnrollmentKey)
    }

    private func validatedSession(_ data: Data) throws -> String {
        let session = String(decoding: data, as: UTF8.self)
        guard session.utf8.count == 64, session.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw IdentityError.invalidBinding
        }
        return session
    }

    func registrationSession(server: URL, person: Person) throws -> String {
        guard DeploymentPolicy.allowsApproval(server) else { throw IdentityError.invalidBinding }
        if let existing = try read("approval-v2-registration") {
            let record = try registration(existing, installation: installationID())
            guard record.origin == server.absoluteString, record.person == person else {
                throw IdentityError.pendingMismatch
            }
            return record.session
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard result == errSecSuccess else { throw IdentityError.storage }
        let session = bytes.map { String(format: "%02x", $0) }.joined()
        let record = RegistrationBinding(version: 1, installation: try installationID(),
                                         origin: server.absoluteString, person: person, session: session)
        try write(JSONEncoder().encode(record), as: "approval-v2-registration")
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

    #if DEBUG || SC_CAPTURE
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
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.face, .simulator)
        #endif
        try await beforeSigning()
        let mlDsa = try measured("ML-DSA-65 key construction + sign", record: record) {
            let key = try MLDSA65.PrivateKey(seedRepresentation: mlDsaData, publicKey: nil)
            return try key.signature(for: data)
        }
        #else
        let context = try faceIDContext()
        defer { context.invalidate() }
        try await approveWithFaceID(context, record: record)
        try await beforeSigning()
        let mlDsa = try measured("ML-DSA-65 key construction + sign", record: record) {
            do {
                let key = try SecureEnclave.MLDSA65.PrivateKey(
                    dataRepresentation: mlDsaData, authenticationContext: context
                )
                return try key.signature(for: data)
            } catch let error as LAError {
                throw IdentityError.authentication(error.code)
            } catch {
                throw IdentityError.keyUnavailable
            }
        }
        #endif
        // Both intervals exclude Keychain reads and include key construction.
        let ecdsa: Data?
        if includeECDSA, let keyData = try? read(ecdsaAccount) {
            ecdsa = try? measured("ECDSA key construction + sign", record: record) {
                #if targetEnvironment(simulator)
                let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
                #else
                let key = try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: keyData, authenticationContext: context
                )
                #endif
                return try key.signature(for: data).derRepresentation
            }
        } else {
            ecdsa = nil
        }
        return ApprovalSignatures(mlDsa: mlDsa, ecdsa: ecdsa)
    }

    private func measured<T>(_ label: String, record: (String, Duration) -> Void, _ work: () throws -> T) rethrows -> T {
        #if DEBUG || SC_CAPTURE
        let algorithm: Cause = label.hasPrefix("ML-DSA") ? .required : .optional
        Diagnostics.current?.record(.key, algorithm)
        var succeeded = false
        #endif
        let started = ContinuousClock.now
        defer {
            let duration = started.duration(to: .now)
            record(label, duration)
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.signature, algorithm) {
                $0.durationMs = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                $0.granted = succeeded
            }
            #endif
        }
        let value = try work()
        #if DEBUG || SC_CAPTURE
        succeeded = true
        #endif
        return value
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
        #if DEBUG || SC_CAPTURE
        Diagnostics.current?.record(.face, .started)
        #endif
        let started = ContinuousClock.now
        defer { record("Face ID wait", started.duration(to: .now)) }
        do {
            let confirmed = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await context.evaluatePolicy(
                    .deviceOwnerAuthenticationWithBiometrics,
                    localizedReason: "Approve this SecureCom call."
                )
            } onCancel: {
                context.invalidate()
            }
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.face, confirmed ? .success : .canceled)
            #endif
            guard confirmed else { throw IdentityError.canceled }
        } catch let error as LAError {
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.face, Diagnostics.error(IdentityError.authentication(error.code)))
            #endif
            throw IdentityError.authentication(error.code)
        }
    }

    private func faceIDContext() throws -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        var error: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        try Self.requireFaceID(enclave: SecureEnclave.isAvailable, type: context.biometryType,
                               available: available, error: error.flatMap { LAError.Code(rawValue: $0.code) })
        return context
    }
    #endif

    private func query(_ name: String) throws -> [String: Any] {
        query(name, installation: try installationID())
    }

    private func query(_ name: String, installation: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "\(installation).\(name)"]
    }

    static func readItem(_ query: [String: Any], context: LAContext) throws -> Data? {
        var attributes = query
        attributes[kSecUseAuthenticationContext as String] = context
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        if status == errSecDecode { throw IdentityError.invalidBinding }
        guard status == errSecSuccess, let data = value as? Data else { throw IdentityError.storage }
        return data
    }

    private func read(_ name: String) throws -> Data? {
        #if DEBUG || SC_CAPTURE
        let scope: Cause = name == mlDsaAccount ? .required : name == ecdsaAccount ? .optional :
            name == "approval-v2-registration" ? .registration : .session
        Diagnostics.current?.record(.storage, scope)
        var result: Cause = .failure
        defer { Diagnostics.current?.record(.storage, result) }
        #endif
        var attributes = try query(name)
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        #if DEBUG || SC_CAPTURE
        if status == errSecItemNotFound { result = .missing }
        #endif
        if status == errSecItemNotFound { return nil }
        if status == errSecDecode { throw IdentityError.invalidBinding }
        guard status == errSecSuccess, let data = value as? Data else { throw IdentityError.storage }
        #if DEBUG || SC_CAPTURE
        result = .success
        #endif
        return data
    }

    private func write(_ data: Data, as name: String) throws {
        var attributes = try query(name)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = data
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            throw IdentityError.storage
        }
    }
}
