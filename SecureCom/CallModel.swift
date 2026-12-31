import Foundation
import Observation
import enum SwiftUI.ScenePhase

struct AudioLeaseClock {
    var now: () -> ContinuousClock.Instant = { .now }
    var sleepUntil: (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }
}

// Retain the v0.4 persistence format. No peer session, intent, approval,
// deadline, token or TLS material is ever restored from disk.
private struct LocalCallEnd: Codable, Equatable {
    let callID: String
    let action: CallEndReason
}

@MainActor @Observable
final class CallModel {
    enum Stage { case idle, authorizing, submitting, waiting, securing, accepted }
    enum Stop { case stopping, retry }
    enum AudioPhase {
        case off, joining, starting, running, retiring

        // Neither an outstanding start nor an unconfirmed stop can prove
        // that the system microphone is off.
        var microphoneOn: Bool? {
            switch self {
            case .off, .joining: false
            case .starting, .retiring: nil
            case .running: true
            }
        }
    }
    #if targetEnvironment(simulator)
    var serverAddress = "http://127.0.0.1:8787"
    #else
    let serverAddress = DeploymentPolicy.phone?.approval ?? ""
    #endif
    var person = Person.john
    var code = ""
    private(set) var enrollment: Enrollment?
    private(set) var installationIssue: IdentityError?
    private(set) var state = CallState()
    private(set) var busy = false
    private(set) var message: String?
    private(set) var connectionIssue: String?
    private(set) var hasReceivedState = false
    private(set) var stage = Stage.idle
    private(set) var stop: Stop?
    private(set) var audioPhase = AudioPhase.off
    private var audioEstablished = false
    @ObservationIgnored private(set) var audioProgress = InitialAudioProgress()
    @ObservationIgnored private(set) var monitor: AudioMonitor?
    @ObservationIgnored private(set) var lastRetirement: AudioRetirement?
    @ObservationIgnored private var observationRetry: ContinuousClock.Instant?
    @ObservationIgnored private var observationFailures = 0
    @ObservationIgnored private var watchFailures = 0
    private(set) var audioServiceStale = false
    @ObservationIgnored private var requestingMicrophone = false
    private let microphone: any MicrophoneAccess
    private(set) var submittingEnd = false
    private(set) var peerVerified = false
    private(set) var verification: PeerVerification?
    private(set) var pairingWarning = false
    #if DEBUG
    let trace = CallTrace()
    #endif

    private let identity: any CallIdentity
    private let requestData: (URLRequest) async throws -> (Data, URLResponse)
    private let defaults: UserDefaults
    private static let localEndKey = "SecureCom.lastLocalCallEnd"
    private var localEnd: LocalCallEnd?
    private let leaseClock: AudioLeaseClock
    private var deadline: ContinuousClock.Instant?
    private var phase: ScenePhase = .active
    private var activation = 0
    private var needsFreshReview = false
    private var revision = 0
    @ObservationIgnored private var refreshGeneration = 0
    private var lastRead: ContinuousClock.Instant?
    private var descriptor: V3Descriptor?
    private var slots: [UInt8] = []
    private var version: String?
    private var startID: UUID?
    @ObservationIgnored private var service: (any CallService)?
    @ObservationIgnored private var store: VerifiedPeerStore?
    @ObservationIgnored private let storage: (any PeerStorage)?
    @ObservationIgnored private var verified: VerifiedPeer?
    @ObservationIgnored private var directory: PeerDirectory?
    @ObservationIgnored private let factory: CallAttemptDriver.Factory
    @ObservationIgnored private var driver: CallAttemptDriver?
    @ObservationIgnored private var retiring: CallAttemptDriver?
    @ObservationIgnored private var attemptTask: Task<Void, Never>?
    @ObservationIgnored private var leaseTimer: Task<Void, Never>?
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var endTask: Task<Void, Never>?
    #if DEBUG || SC_CAPTURE
    @ObservationIgnored private var recording: (log: Diagnostics, op: Int, pending: Bool)?
    #endif

    init(enrollment: Enrollment? = nil, defaults: UserDefaults = .standard,
         leaseClock: AudioLeaseClock? = nil, identity: (any CallIdentity)? = nil,
         requestData: ((URLRequest) async throws -> (Data, URLResponse))? = nil,
         service: (any CallService)? = nil, storage: (any PeerStorage)? = nil,
         microphone: (any MicrophoneAccess)? = nil,
         factory: @escaping CallAttemptDriver.Factory = { try CallHandshake($0, directory: $1) }) {
        self.leaseClock = leaseClock ?? AudioLeaseClock()
        self.identity = identity ?? DeviceIdentity()
        self.service = service
        self.storage = storage
        self.factory = factory
        self.microphone = microphone ?? SystemMicrophoneAccess()
        self.defaults = defaults
        if let requestData {
            self.requestData = requestData
        } else {
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
            self.requestData = { try await session.data(for: $0) }
        }
        if let data = defaults.data(forKey: Self.localEndKey),
           let saved = try? JSONDecoder().decode(LocalCallEnd.self, from: data), !saved.action.isExpiry {
            // Only a local action can be retried. Expiry belongs to the server.
            localEnd = saved
        }
        self.enrollment = enrollment
        if let enrollment { configure(enrollment) } else { checkInstallation() }
        #if DEBUG || SC_CAPTURE
        // Unlocking and first-time setup cannot silently join a recording.
        Diagnostics.registry.prepareLaunch(server: self.enrollment?.server)
        if self.enrollment != nil {
            if let localEnd { Diagnostics.current?.record(.restoredEnd, call: localEnd.callID) { $0.termination = localEnd.action } }
            Diagnostics.current?.record(.installation, .restored) { $0.slot = self.enrollment?.person == .john ? 1 : 2 }
        }
        #endif
    }

    private func configure(_ enrollment: Enrollment) {
        guard let profile = CallDeployment.selected(for: enrollment.server) else {
            service = nil
            connectionIssue = "This installation is outside the configured deployment."
            return
        }
        do {
            if service == nil { service = try V3Transport(profile: profile, enrollment: enrollment) }
            store = VerifiedPeerStore(profile: profile, storage: storage) { [weak self] in self?.invalidatePair() }
            if let localEnd {
                _ = try V3Codec.uuid(localEnd.callID)
                state.callID = localEnd.callID
            }
        } catch {
            service = nil
            connectionIssue = IdentityError.invalidBinding.localizedDescription
        }
    }

    func checkInstallation() {
        guard enrollment == nil, !busy else { return }
        do {
            enrollment = try identity.enrollment()
            if let enrollment {
                code = ""
                message = nil
                configure(enrollment)
                #if DEBUG
                trace.fingerprint = identity.signingFingerprint()
                #endif
            } else { try identity.checkEligibility() }
            installationIssue = nil
        } catch { installationIssue = error as? IdentityError ?? .storage }
    }

    static func allowedServer(_ url: URL) -> Bool { DeploymentPolicy.allowsApproval(url) }

    func register() async {
        guard !busy, enrollment == nil, installationIssue == nil else { return }
        checkInstallation()
        guard enrollment == nil, installationIssue == nil else { return }
        let address = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address, encodingInvalidCharacters: false),
              Self.allowedServer(url), CallDeployment.selected(for: url) != nil else {
            message = "Enter a configured approval server address."
            return
        }
        busy = true
        defer { busy = false }
        let submittedPerson = person
        do {
            let publicKey = try identity.mlDsaPublicKey()
            let session = try identity.registrationSession(server: url, person: submittedPerson)
            var body = [
                "user": submittedPerson.rawValue,
                "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
                "mlDsaPublicKey": publicKey.base64EncodedString(),
                "session": session
            ]
            if let ecdsa = try? identity.ecdsaPublicKey() { body["ecdsaPublicKey"] = ecdsa.base64EncodedString() }
            let destination = url.appending(path: "register")
            var request = URLRequest(url: destination, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (bytes, response) = try await requestData(request)
            guard let http = response as? HTTPURLResponse, http.url == destination,
                  bytes.count <= WireJSON.limit else { throw IdentityError.invalidBinding }
            guard (200..<300).contains(http.statusCode) else {
                message = Self.registrationFailure(bytes)
                return
            }
            struct Registration: Decodable { let session: String; let ecdsaEnrolled: Bool }
            let registered = try JSONDecoder().decode(Registration.self, from: bytes)
            guard registered.session == session else { throw IdentityError.invalidBinding }
            let value = Enrollment(person: submittedPerson, server: url, session: session,
                                   ecdsaEnrolled: registered.ecdsaEnrolled)
            try identity.save(value)
            enrollment = value
            configure(value)
            code = ""
            message = nil
            #if DEBUG
            trace.fingerprint = DeviceIdentity.fingerprint(for: publicKey)
            trace.record(.backend, "Installation registered")
            #endif
        } catch {
            message = (error as? IdentityError)?.localizedDescription ??
                "Can’t reach the approval server. Check the address and connection."
        }
    }

    private static func registrationFailure(_ data: Data) -> String {
        struct Failure: Decodable { let error: String }
        switch (try? JSONDecoder().decode(Failure.self, from: data))?.error {
        case "Setup code invalid or already used": return "Check your setup code and selected user. The code may already be used."
        case "This key is already registered to an installation": return "This signing key is already registered."
        case "Please retry later": return "Too many requests. Wait 10 seconds and try again."
        default: return "The approval service did not accept the request."
        }
    }

    var active: Bool { state.callID != nil && !state.ended }
    var hasCurrentState: Bool {
        phase == .active && !needsFreshReview && hasReceivedState && connectionIssue == nil && !audioServiceStale
    }
    var awaitingEndConfirmation: Bool { localEnd != nil }
    var closureUnconfirmed: Bool { state.roomClosurePending == true || state.participantRemovalPending == true }
    var localApprovalVerified: Bool {
        guard let person = enrollment?.person else { return false }
        return state.results[person.rawValue]?.mlDsa == .verified
    }
    var orphaned: Bool { active && localApprovalVerified && stage == .idle && localEnd == nil }
    var approvalInProgress: Bool { stage == .authorizing || stage == .submitting }
    var canPair: Bool { !active && !busy && hasCurrentState && stop == nil && localEnd == nil && !closureUnconfirmed }
    var canStart: Bool { canPair && verification == nil && peerVerified }
    var canApprove: Bool {
        active && stage == .idle && hasCurrentState && localEnd == nil && peerVerified && !busy &&
            verification == nil && stop == nil && !localApprovalVerified && descriptor != nil
    }

    var endAction: CallEndReason {
        if let localEnd { return localEnd.action }
        // Probe traffic or starting the microphone alone does not establish
        // a conversation. Freeze the action before retiring the attempt.
        if audioEstablished { return .hungUp }
        guard !state.roomAccess, let initiator = state.initiator, initiator != enrollment?.person else {
            return .canceled
        }
        return localApprovalVerified ? .withdrew : .declined
    }
}

extension CallModel {
    // MARK: Local comparison and read-only installation checks

    func showVerification() {
        guard canPair, verification == nil, let store else { return }
        verification = PeerVerification(store: store, identity: { [weak self] in
            try self?.identity.pairingIdentity()
        }, directory: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.requestDirectory()
        }, idle: { [weak self] in self?.canPair == true })
    }

    func dismissVerification() {
        guard let verification else { return }
        if let peer = verification.verified, canPair {
            verified = peer
            peerVerified = true
            pairingWarning = false
            message = nil
        }
        verification.cancel()
        self.verification = nil
    }

    private func invalidatePair() {
        verified = nil
        directory = nil
        peerVerified = false
        pairingWarning = true
        if let driver { stopLocally(driver.binding.id, failure: true) }
    }

    private func requestDirectory() async throws -> PeerDirectory {
        guard let service else { throw IdentityError.invalidBinding }
        let response = try await service.send(.directory)
        try Task.checkCancellation()
        guard case .directory(let directory) = response.reply else { throw V3Error.invalid }
        return directory
    }

    private func review(_ current: PeerDirectory, expected: VerifiedPeer? = nil) throws {
        guard let store, let enrollment, let local = try identity.pairingIdentity(),
              enrollment.person == local.person, enrollment.server.absoluteString == local.origin else {
            try store?.mismatch()
            throw IdentityError.invalidBinding
        }
        let result = try store.review(identity: local, directory: current)
        if case .verified(let peer) = result {
            guard expected == nil || peer == expected else {
                invalidatePair()
                throw IdentityError.invalidBinding
            }
            verified = peer
            peerVerified = true
            pairingWarning = false
            directory = current
        } else {
            verified = nil
            peerVerified = false
            pairingWarning = store.warning
            directory = nil
            if expected != nil { throw IdentityError.invalidBinding }
        }
    }

    private func refreshPeer(expected: VerifiedPeer? = nil, poll: Int? = nil) async throws -> PeerDirectory {
        // An older background lookup must not overwrite a later comparison
        // or turn its own network failure into a current call failure.
        func current() -> Bool { poll == nil || poll == refreshGeneration }
        let epoch = revision
        do {
            let fresh = try await requestDirectory()
            guard current(), epoch == revision, localEnd == nil else { throw CancellationError() }
            try review(fresh, expected: expected)
            return fresh
        } catch {
            guard current(), epoch == revision, !Task.isCancelled else { throw CancellationError() }
            switch error {
            case V3Error.invalid, V3Error.destination, V3Error.size, V3Error.encoding:
                try store?.mismatch()
            default: break
            }
            throw error
        }
    }

    func start() async {
        guard canStart, let service, let expected = verified else { return }
        let intent = UUID()
        startID = intent
        busy = true
        message = nil
        revision += 1
        defer {
            if startID == intent {
                startID = nil
                busy = false
            }
        }
        do {
            _ = try await refreshPeer(expected: expected)
            guard startID == intent, !active, hasCurrentState, localEnd == nil, stop == nil else { return }
            let observation = try await service.send(.call)
            try Task.checkCancellation()
            guard startID == intent, !active, phase == .active, localEnd == nil else { return }
            guard case .view(let view) = observation.reply, view.descriptor != nil,
                  view.state.initiator == enrollment?.person, view.acceptedSlots.isEmpty else { throw V3Error.invalid }
            try apply(observation)
        } catch {
            guard startID == intent else { return }
            message = "Couldn’t start the call. Check the connection and the verified installation."
            await refresh()
        }
    }

    // MARK: Single state observer

    var pollID: Int? { enrollment != nil && phase == .active && service != nil ? activation : nil }

    func sceneChanged(_ next: ScenePhase) {
        guard phase != next else { return }
        #if DEBUG || SC_CAPTURE
        if next == .active && phase == .background { Diagnostics.current?.calibrate() }
        Diagnostics.current?.record(.scene, next == .active ? .active : next == .background ? .background : .inactive,
                                    call: state.callID)
        #endif
        expireIfNeeded()
        phase = next
        needsFreshReview = true
        if phase == .active {
            activation += 1
            checkInstallation()
        }
        // During initial audio even a short interruption invalidates the
        // authorization. A permission prompt before Join has no audio intent.
        if phase != .active, audioPhase != .off, let driver { stopLocally(driver.binding.id) }
        if phase == .background {
            verification?.cancel()
            verification = nil
            if startID != nil { startID = nil; busy = false; revision += 1 }
            if let driver { stopLocally(driver.binding.id) }
        }
        driver?.stateChanged()
    }

    func poll(_ id: Int) async {
        guard let service, pollID == id else { return }
        // A restored marker can outlive the service acknowledgment. Read
        // current state first so a terminal or replacement call clears it
        // without another POST. Manual End stays independent of this poll.
        while pollID == id, !Task.isCancelled {
            if let retry = observationRetry, leaseClock.now() < retry {
                do { try await leaseClock.sleepUntil(retry) } catch { return }
                guard pollID == id, !Task.isCancelled else { return }
            }
            await refresh()
            guard pollID == id, !Task.isCancelled else { return }
            do {
                if let version, connectionIssue == nil, localEnd == nil {
                    try await service.wait(.changes(version))
                    watchFailures = 0
                } else {
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                if Task.isCancelled { return }
                if let driver, audioPhase != .off {
                    if !observationInterrupted(error, watch: true) { stopLocally(driver.binding.id, failure: true) }
                    continue
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func refresh() async {
        guard phase == .active, let service else { return }
        if let retry = observationRetry, leaseClock.now() < retry { return }
        refreshGeneration += 1
        let poll = refreshGeneration
        var epoch = revision
        let foreground = activation
        do {
            let result = try await service.send(.state())
            guard !Task.isCancelled, poll == refreshGeneration, epoch == revision, pollID == foreground else { return }
            guard try apply(result) else {
                if let pending = localEnd, !submittingEnd { submitEnd(pending) }
                return
            }
            // Applying a new call advances the revision. The directory
            // check belongs to that new call, including any error it returns.
            epoch = revision
            if verification == nil, localEnd == nil, stop == nil, startID == nil {
                _ = try await refreshPeer(expected: driver?.binding.peer, poll: poll)
            }
            guard !Task.isCancelled, poll == refreshGeneration, epoch == revision,
                  pollID == foreground else { return }
            // Only the current foreground poll can release this barrier.
            // An older call-scoped response may still shorten the lease,
            // but must not authorize work while peer review is pending.
            if needsFreshReview {
                needsFreshReview = false
                driver?.stateChanged()
            }
            observationFailures = 0
            observationRetry = nil
            monitor?.succeeded(.observation)
            if let pending = localEnd, !submittingEnd { submitEnd(pending) }
        } catch {
            guard !Task.isCancelled, phase == .active, foreground == activation,
                  !(error is CancellationError) else { return }
            guard poll == refreshGeneration, epoch == revision else { return }
            // A failed read leaves the exact saved End actionable. A failed
            // POST retains the marker for the next poll or explicit retry.
            if let pending = localEnd, !submittingEnd { submitEnd(pending) }
            needsFreshReview = true
            let terminal: Bool
            switch error {
            case V3Error.incompatible, V3Error.response(404, _), V3Error.response(409, _):
                connectionIssue = "Calls unavailable. Update both apps and the approval server."
                terminal = true
            case V3Error.response(401, _), V3Error.response(403, _):
                connectionIssue = "The approval server denied access."
                terminal = true
            case is URLError, V3Error.response(429, _), V3Error.response(500, _), V3Error.response(502, _),
                 V3Error.response(503, _), V3Error.response(504, _):
                connectionIssue = "Can’t reach the approval server. Check your connection."
                terminal = false
            default:
                connectionIssue = "The call or installation couldn’t be verified."
                terminal = true
            }
            if !terminal, observationInterrupted(error) { return }
            if terminal || audioPhase != .off, let driver { stopLocally(driver.binding.id, failure: true) }
        }
    }

    @discardableResult
    private func apply(_ observation: V3Transport.Observation) throws -> Bool {
        guard case .view(let view) = observation.reply else { throw V3Error.invalid }
        var next = view.state
        let changed = state.callID != next.callID
        if let lastRead, lastRead > observation.started {
            // The older request may have reached the server later. It can
            // never promote state, but same-call revocation and earlier
            // authority still apply, even behind a newer scoped renewal.
            guard !changed, active, let driver, monitor != nil else { return false }
            if !next.ended {
                guard view.descriptor == driver.binding.descriptor, view.acceptedSlots == [1, 2],
                      next.roomAccess, next.recoveryID == nil, next.missingAudio?.isEmpty != false,
                      next.participantRemovalPending != true, let ms = next.audioLeaseRemainingMs,
                      let deadline else { throw V3Error.invalid }
                let cap = observation.started + .milliseconds(ms)
                if monitor?.restrictProposal(to: cap) == true { driver.shortenLease(to: cap) }
                if cap < deadline {
                    state.audioDeadline = cap
                    setDeadline(cap)
                    expireIfNeeded()
                }
                return false
            }
        }
        if let pending = localEnd {
            if next.callID == pending.callID && !next.ended { return false }
            clearPending(pending)
        }
        if !changed && state.ended && !next.ended { throw V3Error.invalid }
        if !changed && !next.ended, let descriptor {
            guard descriptor == view.descriptor, Set(slots).isSubset(of: view.acceptedSlots)
            else { throw V3Error.invalid }
        }
        if changed || next.ended {
            if driver != nil { retire() }
            setDeadline(nil)
            if changed {
                revision += 1
                message = nil
                #if DEBUG
                trace.beginCall()
                #endif
            }
        } else if expireIfNeeded() { return false }
        if !next.ended {
            let remaining = next.roomAccess ? next.audioLeaseRemainingMs : next.approvalRemainingMs
            if let remaining {
                let candidate = observation.started + .milliseconds(remaining)
                let sameWindow = !changed && state.roomAccess == next.roomAccess
                if sameWindow, monitor?.restrictProposal(to: candidate) == true {
                    driver?.shortenLease(to: candidate)
                }
                let bound = sameWindow ? min(deadline ?? candidate, candidate) : candidate
                if next.roomAccess { next.audioDeadline = bound }
                else { next.estimatedApprovalExpiry = bound }
            }
        }
        #if DEBUG
        let old = state
        #endif
        state = next
        descriptor = view.descriptor
        slots = view.acceptedSlots
        version = observation.version
        lastRead = max(lastRead ?? observation.started, observation.started)
        hasReceivedState = true
        connectionIssue = nil
        if active {
            if verification != nil { dismissVerification() }
            setDeadline(next.audioDeadline ?? next.estimatedApprovalExpiry)
            if expireIfNeeded() { return false }
            if let driver, (driver.binding.descriptor != descriptor ||
                            (localApprovalVerified && stage == .authorizing) ||
                            next.recoveryID != nil || next.missingAudio?.isEmpty == false ||
                            next.participantRemovalPending == true) {
                stopLocally(driver.binding.id, failure: true)
                return false
            }
        }
        #if DEBUG
        if old.callID != next.callID, active { trace.record(.backend, "Call request received") }
        if next.ended && (!old.ended || changed) { trace.revokeApprovals(outcome: endDescription) }
        if active, old.results != next.results {
            for person in Person.allCases where old.results[person.rawValue] != next.results[person.rawValue] {
                if let result = next.results[person.rawValue] {
                    trace.record(.backend, "\(person.rawValue) · ML-DSA-65 \(result.mlDsa.title)", step: .verification)
                }
            }
        }
        #endif
        #if DEBUG || SC_CAPTURE
        if let log = Diagnostics.current, observation.recordingEpoch == log.epoch {
            log.record(.applied, call: next.callID) {
                $0.appliedRequest = observation.requestAlias
                $0.state(next, person: enrollment?.person)
            }
        }
        #endif
        driver?.stateChanged()
        return true
    }

    var endDescription: String {
        guard let termination = state.termination else { return "Call ended" }
        if let by = termination.by { return "\(by.rawValue) \(termination.reason.outcome)" }
        return "Call ended · \(termination.reason.outcome)"
    }

    private func setDeadline(_ value: ContinuousClock.Instant?) {
        guard deadline != value else { return }
        if let value, let deadline, value < deadline, audioPhase != .off {
            driver?.shortenLease(to: value)
        }
        deadline = value
        leaseTimer?.cancel()
        leaseTimer = nil
        guard let value, let id = state.callID else { return }
        let sleep = leaseClock.sleepUntil
        leaseTimer = Task { [weak self] in
            do { try await sleep(value) } catch { return }
            guard let self, !Task.isCancelled, self.deadline == value, self.state.callID == id else { return }
            self.expireIfNeeded()
        }
    }

    @discardableResult
    private func expireIfNeeded() -> Bool {
        guard let deadline, leaseClock.now() >= deadline, active, let id = state.callID else { return false }
        stopLocally(id, expired: true)
        return true
    }
}

extension CallModel {
    // MARK: Attempt ownership and authorization

    /// Called synchronously by both layouts. Reserve before the first await.
    func approveIntent(_ renderedID: String) {
        guard !expireIfNeeded(), canApprove, driver == nil, let service, let peer = verified,
              let descriptor, descriptor.callID == renderedID else { return }
        let current = CallAttemptDriver(binding: .init(descriptor: descriptor, peer: peer),
                                        service: service, model: self, factory: factory)
        driver = current
        stage = .authorizing
        message = nil
        #if DEBUG || SC_CAPTURE
        if let log = Diagnostics.current {
            let op = log.nextOperation()
            recording = (log, op, false)
            off(renderedID)
            attemptTask = Task {
                await Diagnostics.$owningEpoch.withValue(log.epoch) {
                    await Diagnostics.$operation.withValue(op) { await current.run() }
                }
            }
            return
        }
        #endif
        attemptTask = Task { await current.run() }
    }

    private func owns(_ attempt: CallAttemptDriver) throws {
        try Task.checkCancellation()
        guard driver === attempt, !expireIfNeeded(), localEnd == nil, active,
              attempt.binding.descriptor == descriptor, attempt.binding.peer == verified,
              state.recoveryID == nil, state.missingAudio?.isEmpty != false,
              state.participantRemovalPending != true, phase != .background else { throw CancellationError() }
    }

    func permission(for attempt: CallAttemptDriver) throws -> AttemptPermission {
        try owns(attempt)
        if audioPhase == .running { try checkAudio(attempt) }
        guard hasCurrentState || continuingAudio else { return .suspended }
        return .active(lease: slots == [1, 2] ? deadline : nil)
    }

    private func checkSigning(_ attempt: CallAttemptDriver) throws {
        try owns(attempt)
        guard let directory, hasCurrentState else { throw CancellationError() }
        try review(directory, expected: attempt.binding.peer)
        try owns(attempt)
    }

    func revalidate(_ attempt: CallAttemptDriver) async throws -> PeerDirectory {
        try owns(attempt)
        guard let service else { throw IdentityError.invalidBinding }
        let response = try await service.send(.state(callID: attempt.binding.id))
        try owns(attempt)
        try apply(response)
        try owns(attempt)
        let refreshed = try await refreshPeer(expected: attempt.binding.peer)
        try owns(attempt)
        return refreshed
    }

    func authorize(_ attempt: CallAttemptDriver, challenge: V3Challenge, owner: any HandshakeOwner) async throws {
        try checkSigning(attempt)
        guard stage == .authorizing, !localApprovalVerified, let enrollment else { throw V3Error.invalid }
        let auth = ApprovalAuthorization(challenge: challenge, publicKey: owner.publicKey,
                                         ownKey: attempt.binding.peer.identity.publicKey,
                                         now: { UInt64(Date.now.timeIntervalSince1970 * 1000) })
        try await auth.perform(check: { try self.checkSigning(attempt) }, refresh: {
            _ = try await self.revalidate(attempt)
        }, prepare: { challenge, now in
            try await owner.prepare(challenge, now: now)
        }, sign: { payload, beforeSigning in
            try await self.identity.sign(payload, includeECDSA: enrollment.ecdsaEnrolled, beforeSigning: {
                // Face ID may temporarily deactivate all scenes. Never
                // continue on the pre-prompt view after returning.
                try await attempt.waitForForeground()
                try await beforeSigning()
            }, record: { label, duration in
                #if DEBUG
                guard self.driver === attempt else { return }
                self.trace.record(.device, "\(label) · \(duration.traceMilliseconds) ms", step: .approval)
                #endif
            })
        }, submit: { signed in
            _ = try await self.revalidate(attempt)
            try self.checkSigning(attempt)
            guard UInt64(Date.now.timeIntervalSince1970 * 1000) < signed.challenge.expires else {
                throw ApprovalAuthorization.Refusal.stale
            }
            try await attempt.submit(signed, publicKey: owner.publicKey)
        })
    }

    func applyApproval(_ result: V3Transport.Observation, for attempt: CallAttemptDriver) throws {
        try owns(attempt)
        try apply(result)
        try owns(attempt)
    }

    func progress(_ event: AttemptProgress, for attempt: CallAttemptDriver) throws {
        try owns(attempt)
        let id = attempt.binding.id
        switch event {
        case .submitting:
            guard stage == .authorizing, !localApprovalVerified, hasCurrentState else { throw V3Error.invalid }
            try checkSigning(attempt)
            stage = .submitting
            #if DEBUG || SC_CAPTURE
            recording?.pending = true
            observe(.approvalSubmission, .submitted, id)
            #endif
        case .uncertain:
            #if DEBUG || SC_CAPTURE
            recording?.pending = false
            observe(.authorityResult, .unknown, id)
            #endif
        case .denied:
            #if DEBUG || SC_CAPTURE
            recording?.pending = false
            observe(.authorityResult, .denied, id)
            #endif
        case .approved:
            guard localApprovalVerified, stage == .submitting else { throw V3Error.invalid }
            stage = .waiting
            #if DEBUG || SC_CAPTURE
            recording?.pending = false
            observe(.authorityResult, .confirmed, id)
            #endif
        case .verifying(let success):
            #if DEBUG || SC_CAPTURE
            for slot in [1, 2] { observe(.recordVerification, success ? .success : .failure, id) { $0.slot = slot } }
            #endif
        case .securing:
            guard stage == .waiting, slots == [1, 2], hasCurrentState else { throw V3Error.invalid }
            stage = .securing
            #if DEBUG || SC_CAPTURE
            observe(.handshake, .started, id)
            off(id)
            #endif
        case .confirming:
            #if DEBUG || SC_CAPTURE
            observe(.handshake, .confirmed, id)
            #endif
        case .accepted:
            guard stage == .securing, slots == [1, 2], hasCurrentState else { throw V3Error.invalid }
            stage = .accepted
            #if DEBUG || SC_CAPTURE
            observe(.bilateralAccept, .success, id)
            off(id)
            #endif
            #if DEBUG
            trace.record(.device, "Peer acceptance verified · microphone off", step: .room)
            #endif
        case .handshakeFailed:
            #if DEBUG || SC_CAPTURE
            observe(.handshake, .failure, id)
            #endif
        }
    }

    func attemptFailed(_ attempt: CallAttemptDriver, error: Error) {
        guard driver === attempt else { return }
        if stage == .authorizing, error as? IdentityError == .canceled {
            message = IdentityError.canceled.localizedDescription
            retire()
            return
        }
        message = audioPhase == .off ? "Couldn’t verify this call. Audio stayed off." : "Couldn’t continue protected audio."
        stopLocally(attempt.binding.id, failure: true)
    }

    // MARK: Interruptible local stop and separately retried remote End

    func endCall(_ renderedID: String) {
        guard active, state.callID == renderedID else { return }
        stopLocally(renderedID)
    }

    func relayClosed(_ attempt: CallAttemptDriver) {
        guard driver === attempt else { return }
        stopLocally(attempt.binding.id, checkFirst: true)
    }

    private func stopLocally(_ id: String, failure: Bool = false, expired: Bool = false, checkFirst: Bool = false) {
        guard active, state.callID == id else { return }
        if let localEnd {
            if localEnd.callID == id { submitEnd(localEnd) }
            return
        }
        let pending = LocalCallEnd(callID: id, action: endAction)
        revision += 1
        localEnd = pending
        retire(failure: failure, expired: expired)
        setDeadline(nil)
        if expired {
            message = audioPhase == .off ? "Call approval expired. Audio stayed off." : "Call approval expired."
        }
        defaults.set(try? JSONEncoder().encode(pending), forKey: Self.localEndKey)
        if checkFirst {
            // A conflict on its own is ambiguous. Reconcile the original
            // ID after the local stop. A still-active call needs our End.
            endTask = Task { [weak self] in
                guard let self, self.localEnd == pending else { return }
                await self.refresh()
                if self.localEnd == pending { self.submitEnd(pending) }
            }
        } else { submitEnd(pending) }
    }

    private func retire(failure: Bool = false, expired: Bool = false) {
        guard let owner = driver else { return }
        driver = nil
        stage = .idle
        owner.revoke()
        if audioPhase != .off {
            audioPhase = .retiring
            audioEstablished = false
            monitor = nil
            audioServiceStale = false
            observationRetry = nil
            observationFailures = 0
            watchFailures = 0
            audioProgress = InitialAudioProgress()
        }
        attemptTask?.cancel()
        attemptTask = nil
        retiring = owner
        #if DEBUG || SC_CAPTURE
        // A cancellation or failed read-back cannot establish rejection.
        if recording?.pending == true {
            recording?.pending = false
            observe(.authorityResult, .unknown, owner.binding.id)
        }
        observe(.attemptCanceled, expired ? .expired : failure ? .failure : .canceled, owner.binding.id) { event in
            if let deadline {
                // Diagnostic projection only. Local authority always uses ContinuousClock.
                let remaining = leaseClock.now().duration(to: deadline).components
                let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
                event.deadline = max(0, event.wall + Int(ms))
            }
        }
        // Closing admission is immediate. Only close() can confirm that
        // the running engine has stopped and all handoffs have drained.
        if audioPhase == .off { off(owner.binding.id) }
        #endif
        retryStop()
    }

    func retryStop() {
        guard closeTask == nil, let owner = retiring else { return }
        stop = .stopping
        closeTask = Task { [weak self] in
            let closed = await owner.close()
            let receipt = await owner.retirement
            guard let self, self.retiring === owner else { return }
            self.closeTask = nil
            if closed {
                self.lastRetirement = receipt
                #if DEBUG || SC_CAPTURE
                self.off(owner.binding.id)
                self.recording = nil
                #endif
                self.retiring = nil
                self.audioPhase = .off
                self.audioProgress = InitialAudioProgress()
                self.stop = nil
            } else { self.stop = .retry }
        }
    }

    private func clearPending(_ pending: LocalCallEnd) {
        guard localEnd == pending else { return }
        localEnd = nil
        submittingEnd = false
        defaults.removeObject(forKey: Self.localEndKey)
        endTask?.cancel()
        endTask = nil
    }

    private func submitEnd(_ pending: LocalCallEnd) {
        guard !submittingEnd, pending == localEnd, let service else { return }
        submittingEnd = true
        endTask = Task { [weak self] in
            do {
                let result = try await service.send(.hangup(callID: pending.callID,
                                                             action: pending.action == .hungUp ? .hangup : .cancel))
                guard let self, self.localEnd == pending, !Task.isCancelled else { return }
                guard case .view(let view) = result.reply, view.state.ended, view.state.callID == pending.callID
                else { throw V3Error.invalid }
                self.clearPending(pending)
                self.revision += 1
                try self.apply(result)
            } catch {
                guard let self, self.localEnd == pending else { return }
                self.submittingEnd = false
                self.endTask = nil
                if case V3Error.response(502, _) = error {
                    self.message = "Call ended locally. Audio server cleanup is unconfirmed."
                } else { self.message = "Call ended locally. Waiting for the service to confirm." }
            }
        }
    }

    #if DEBUG || SC_CAPTURE
    private func observe(_ kind: RunEventKind, _ cause: Cause, _ id: String,
                         _ fields: (inout RunEvent) -> Void = { _ in }) {
        guard let recording, Diagnostics.current === recording.log else { return }
        recording.log.record(kind, cause, call: id) {
            $0.op = recording.op
            fields(&$0)
        }
    }

    private func off(_ id: String) {
        observe(.audioOff, .confirmed, id) { $0.mic = false; $0.running = false; $0.live = false }
    }

    func recordAudioRender() {
        Diagnostics.current?.record(.render, call: state.callID) {
            $0.mic = audioPhase.microphoneOn
            $0.live = false
            $0.fresh = hasCurrentState
        }
    }
    #endif
}

// MARK: Initial audio authority

extension CallModel {
    struct AudioEntry {
        var accepted, available, ending: Bool
        var permitsIntent: Bool { accepted && available && !ending }
    }

    var audioEntry: AudioEntry {
        AudioEntry(accepted: stage == .accepted && hasCurrentState && peerVerified &&
                       state.roomAccess && slots == [1, 2],
                   available: audioPhase == .off && !requestingMicrophone && stop == nil && !closureUnconfirmed,
                   ending: awaitingEndConfirmation)
    }

    private func acceptedAttempt(_ renderedID: String) -> CallAttemptDriver? {
        guard audioEntry.permitsIntent, let driver, driver.binding.id == renderedID,
              (try? owns(driver)) != nil else { return nil }
        return driver
    }

    /// No permission request runs as a side effect of approval or TLS. Even
    /// a successful system prompt leaves the call waiting for a separate Join.
    func requestMicrophoneAccess(_ renderedID: String) async {
        guard let attempt = acceptedAttempt(renderedID), !microphone.granted else { return }
        requestingMicrophone = true
        let allowed = await microphone.request()
        requestingMicrophone = false
        guard driver === attempt, (try? owns(attempt)) != nil else { return }
        message = allowed && microphone.granted ? nil : "Allow microphone access in Settings to join audio."
    }

    /// Exercised by the hosted simulator checks. Neither layout has Join yet.
    func joinAudio(_ renderedID: String) {
        guard let attempt = acceptedAttempt(renderedID) else { return }
        guard microphone.granted else {
            message = "Allow microphone access in Settings to join audio."
            return
        }
        message = nil
        lastRetirement = nil
        audioPhase = .joining
        attempt.joinAudio()
    }

    func checkAudio(_ attempt: CallAttemptDriver) throws {
        try owns(attempt)
        guard stage == .accepted, audioPhase != .off, hasCurrentState || continuingAudio, peerVerified, stop == nil,
              !closureUnconfirmed, slots == [1, 2], state.roomAccess, deadline != nil,
              microphone.granted else { throw V3Error.invalid }
        if let monitor, leaseClock.now() >= monitor.stall { throw V3Error.invalid }
    }

    func awaitingPresence(_ version: String, for attempt: CallAttemptDriver) throws -> Bool {
        try checkAudio(attempt)
        return self.version == version
    }

    func authorizeAudio(_ decision: AudioDecision, session: String, response: V3Transport.Observation,
                        for attempt: CallAttemptDriver) throws -> InitialAudioGrant? {
        try checkAudio(attempt)
        guard case .view(let view) = response.reply, view.descriptor == attempt.binding.descriptor,
              view.acceptedSlots == [1, 2], view.state.audioSessionCurrent == true,
              view.state.audioLeaseRenewed == false, view.state.recoveryID == nil,
              view.state.missingAudio?.isEmpty != false, view.state.participantRemovalPending != true,
              let listening = view.audioPresenceReady, let remaining = view.state.audioLeaseRemainingMs,
              let directory else { throw V3Error.invalid }
        // A concurrent poll may have supplied a stricter bound. Even a
        // reply too old to replace the view can shorten the session.
        try apply(response)
        try checkAudio(attempt)
        guard let deadline else { throw V3Error.invalid }
        let bound = min(deadline, response.started + .milliseconds(remaining))
        setDeadline(bound)
        try checkAudio(attempt)
        guard decision == .begin && audioPhase == .joining ||
              decision == .activate && audioProgress.latest?.stage == .refreshing ||
              decision == .release && audioProgress.latest?.stage == .confirmed else { throw V3Error.invalid }
        if !listening && decision == .begin { return nil }
        guard listening, self.version == response.version, response.version != nil else { throw V3Error.invalid }
        try review(directory, expected: attempt.binding.peer)
        try checkAudio(attempt)
        let now = leaseClock.now()
        guard now >= response.started, now < response.started + .seconds(1), now < bound else { throw V3Error.invalid }
        if decision == .release { audioPhase = .starting }
        return InitialAudioGrant(decision: decision, callID: attempt.binding.id, slot: attempt.binding.slot,
                                 session: session, deadline: bound, foreground: phase == .active,
                                 intent: audioPhase != .off, permission: microphone.granted, presence: listening,
                                 requestedAt: response.started, revision: decision.rawValue)
    }

    func observeAudio(_ sample: InitialAudioSample, decision: AudioDecision,
                      for attempt: CallAttemptDriver) throws {
        try checkAudio(attempt)
        try audioProgress.record(sample, decision: decision)
        if sample.systemInput {
            let now = leaseClock.now()
            if audioPhase == .starting, let deadline {
                monitor = AudioMonitor(start: now, deadline: deadline)
                audioPhase = .running
            }
            guard audioPhase == .running, monitor != nil else { throw V3Error.invalid }
            try monitor?.observe(sample, now: now)
            if decision == .renew, let bound = try monitor?.applied(at: now) {
                setDeadline(bound)
                state.audioDeadline = bound
            }
        }
        // The End label observes this one change, never the frame counters.
        if !audioEstablished && audioProgress.hasDuplexProgress { audioEstablished = true }
    }
}

extension CallModel {
    // MARK: Established audio only

    private var continuingAudio: Bool {
        guard phase == .active, audioPhase == .running, audioEstablished, let monitor,
              let deadline, microphone.granted, stop == nil, !closureUnconfirmed else { return false }
        return leaseClock.now() < min(deadline, monitor.stall)
    }

    // Local eligibility only. Presentation and independent peer evidence
    // remain separate. Never infer a live call from a successful POST.
    var audioReadyForPresentation: Bool {
        hasCurrentState && continuingAudio && monitor?.recent(leaseClock.now()) == true
    }

    private func serviceInterrupted() {
        audioServiceStale = true
        if let deadline, monitor?.restrictProposal(to: deadline) == true {
            driver?.shortenLease(to: deadline)
        }
    }

    private func observationInterrupted(_ error: Error, watch: Bool = false) -> Bool {
        let attempt = watch ? watchFailures : observationFailures
        guard continuingAudio, let deadline,
              let retry = AudioMonitor.retryTime(error, attempt: attempt,
                                                 now: leaseClock.now(), deadline: deadline) else { return false }
        if watch { watchFailures += 1 } else { observationFailures += 1 }
        observationRetry = retry
        monitor?.invalidate(until: retry, lane: .observation)
        serviceInterrupted()
        return true
    }

    func beginPresence(_ attempt: CallAttemptDriver) throws -> ContinuousClock.Instant {
        try checkAudio(attempt)
        return leaseClock.now()
    }

    func presenceRotated(_ attempt: CallAttemptDriver, started: ContinuousClock.Instant) throws {
        try checkAudio(attempt)
        let now = leaseClock.now()
        // A short or unsolicited success is not a normal held wait. Never
        // convert one into a fast reconnect loop or another setup attempt.
        guard continuingAudio, now >= started + .seconds(23) else { throw V3Error.invalid }
        monitor?.rotated(at: now)
        serviceInterrupted()
    }

    func interruptedWait(_ attempt: CallAttemptDriver, error: Error, attemptNumber: Int,
                         relay: Bool) throws -> ContinuousClock.Instant? {
        try owns(attempt)
        guard continuingAudio, let deadline,
              let retry = AudioMonitor.retryTime(error, attempt: attemptNumber,
                                                 now: leaseClock.now(), deadline: deadline) else { return nil }
        monitor?.invalidate(until: retry, lane: relay ? .relay : nil)
        serviceInterrupted()
        return retry
    }

    func relayReached(_ attempt: CallAttemptDriver) throws {
        try owns(attempt)
        monitor?.succeeded(.relay)
    }

    func nextAudioCheck(_ attempt: CallAttemptDriver) throws -> AudioCheck? {
        try checkAudio(attempt)
        guard let deadline, monitor != nil else { throw V3Error.invalid }
        let request = try monitor?.next(now: leaseClock.now(), deadline: deadline)
        audioServiceStale = monitor?.stale == true
        return request
    }

    func dispatchAudioCheck(_ request: AudioCheck, for attempt: CallAttemptDriver) throws {
        try checkAudio(attempt)
        guard let deadline, monitor != nil else { throw V3Error.invalid }
        guard try monitor?.dispatch(request, now: leaseClock.now(), deadline: deadline) == true else {
            serviceInterrupted()
            throw AudioCheck.DispatchError.superseded
        }
    }

    func missedAudioCheck(_ request: AudioCheck, error: Error, for attempt: CallAttemptDriver) throws {
        try checkAudio(attempt)
        guard continuingAudio, let deadline, monitor != nil else { throw error }
        let now = leaseClock.now()
        _ = try monitor?.consume(request, now: now)
        try monitor?.retry(error, now: now, deadline: deadline)
        audioServiceStale = true
    }

    func checkedAudio(_ request: AudioCheck, session: String, response: V3Transport.Observation,
                      for attempt: CallAttemptDriver) throws -> InitialAudioGrant? {
        try checkAudio(attempt)
        try request.validate(response, binding: attempt.binding)
        guard continuingAudio, let directory, let deadline, case .view(let view) = response.reply,
              let version = response.version,
              let listening = view.audioPresenceReady, let renewed = view.state.audioLeaseRenewed,
              let remaining = view.state.audioLeaseRemainingMs
        else { throw V3Error.invalid }
        let now = leaseClock.now()
        guard response.started <= now else { throw V3Error.invalid }
        let timely = try monitor?.consume(request, now: now) == true
        let bound = response.started + .milliseconds(remaining)
        // Even a superseded or late read can shorten the current lease.
        if bound < deadline { setDeadline(bound) }
        try checkAudio(attempt)
        let ordered = lastRead.map { $0 <= response.started } ?? true
        if ordered { try apply(response) }
        try checkAudio(attempt)
        guard listening, ordered, timely, self.version == version, !needsFreshReview else {
            guard let limit = self.deadline else { throw V3Error.invalid }
            try monitor?.retry(URLError(.timedOut), now: now, deadline: limit)
            audioServiceStale = true
            return nil
        }
        try review(directory, expected: attempt.binding.peer)
        try checkAudio(attempt)
        let decision = leaseClock.now()
        guard decision < response.started + .seconds(1), decision < bound, monitor?.recent(decision) == true
        else { throw V3Error.invalid }
        // A scoped confirmation can clear a transient outage. Only a real
        // renewal may move the earlier lease forward. SecureMedia must also
        // independently verify fresh frame and RTP progress before applying it.
        guard let limit = self.deadline else { throw V3Error.invalid }
        if !renewed {
            monitor?.confirmed(request, now: decision, deadline: limit)
            audioServiceStale = false
            return nil
        }
        guard let proposal = try monitor?.propose(request, started: response.started, limit: bound)
        else { throw V3Error.invalid }
        return InitialAudioGrant(decision: .renew, callID: attempt.binding.id, slot: attempt.binding.slot,
                                 session: session, deadline: proposal.deadline, foreground: phase == .active,
                                 intent: audioPhase == .running, permission: microphone.granted, presence: listening,
                                 requestedAt: response.started, revision: proposal.revision)
    }
}
