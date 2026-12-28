import Foundation
import Observation

/// Shared by the setup presentations. A saved match requires two fresh
/// observations of the same pair separated by explicit local comparison.
@MainActor @Observable
final class PeerVerification {
    enum Phase: Equatable {
        case loading, waiting, comparing, verified, mismatch, canceled
        case busy, locked, missingKey, invalidEnrollment, unavailable, incompatible
    }

    private let store: VerifiedPeerStore
    private let identity: () throws -> PeerIdentity?
    private let directory: () async throws -> PeerDirectory
    private let idle: () -> Bool
    private var operation = UUID()
    private var candidate: PairComparison?
    private(set) var checked = Set<Int>()
    private(set) var verified: VerifiedPeer?
    private(set) var phase: Phase = .loading
    private(set) var warning = false

    var groups: [String] { candidate?.groups ?? [] }
    var person: Person? { candidate?.identity.person }
    var profile: CallDeployment { store.profile }
    var canConfirm: Bool {
        phase == .comparing && checked.count == 16 && candidate != nil && idle()
    }

    init(store: VerifiedPeerStore, identity: @escaping () throws -> PeerIdentity?,
         directory: @escaping () async throws -> PeerDirectory, idle: @escaping () -> Bool) {
        self.store = store
        self.identity = identity
        self.directory = directory
        self.idle = idle
    }

    private func clear(_ next: Phase) {
        operation = UUID()
        checked.removeAll()
        candidate = nil
        verified = nil
        phase = next
    }

    func toggle(_ index: Int) {
        guard phase == .comparing, (0..<16).contains(index), idle() else { return }
        if !checked.insert(index).inserted { checked.remove(index) }
    }

    func cancel() { clear(.canceled) }

    func different() {
        guard phase == .comparing else { return }
        refuse()
    }

    private func refuse() {
        clear(.mismatch)
        warning = true
        do { try store.mismatch() }
        catch { phase = .locked }
    }

    func start() async { await refresh(matching: nil) }

    func confirm() async {
        guard canConfirm, let candidate else { return }
        await refresh(matching: candidate)
    }

    private func refresh(matching previous: PairComparison?) async {
        let selected = checked
        clear(.loading)
        let current = operation
        warning = store.warning
        guard idle() else { phase = .busy; return }
        do {
            try Task.checkCancellation()
            guard let local = try identity() else { phase = .invalidEnrollment; return }
            guard profile.matches(approval: local.origin, media: profile.media) else { refuse(); return }
            let fresh = try await directory()
            guard current == operation else { return }
            try Task.checkCancellation()
            guard idle() else { phase = .busy; return }
            guard try identity() == local else {
                try store.mismatch()
                warning = true
                phase = .invalidEnrollment
                return
            }
            switch try store.review(identity: local, directory: fresh, comparing: previous) {
            case .waiting:
                phase = .waiting
            case .mismatch:
                warning = true
                phase = .mismatch
            case .verified(let peer):
                verified = peer
                phase = .verified
                warning = false
            case .compare(let next, let changed):
                if let previous, previous == next, changed == warning {
                    verified = try store.save(next, checked: selected)
                    phase = .verified
                    warning = false
                } else {
                    candidate = next
                    warning = changed || previous != nil
                    phase = .comparing
                }
            }
        } catch {
            guard current == operation else { return }
            if Task.isCancelled { phase = .canceled; return }
            warning = warning || store.warning
            switch error {
            // A strict decoder can reject the directory before review sees it.
            // Treat this like a rejected pair, distinct from a network outage.
            case V3Error.invalid, V3Error.encoding, V3Error.destination, V3Error.size: refuse()
            case V3Error.incompatible: phase = .incompatible
            case is CancellationError: phase = .canceled
            case IdentityError.storage: phase = .locked
            case IdentityError.keyUnavailable: phase = .missingKey
            case is IdentityError: phase = .invalidEnrollment
            default: phase = .unavailable
            }
        }
    }
}
