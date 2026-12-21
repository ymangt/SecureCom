import Foundation
import Observation
import enum SwiftUI.ScenePhase

nonisolated enum Person: String, Codable, CaseIterable, Identifiable {
    case john = "John"
    case mark = "Mark"

    var id: Self { self }
    var peer: Person { self == .john ? .mark : .john }
}

nonisolated enum CallEndReason: String, Codable {
    case canceled, declined, withdrew, hungUp, approvalExpired

    var actionTitle: String {
        switch self {
        case .canceled: "Cancel"
        case .declined: "Decline"
        case .withdrew: "Withdraw"
        case .hungUp: "Hang Up"
        case .approvalExpired: "End Call"
        }
    }

    var outcome: String {
        switch self {
        case .canceled: "canceled the call"
        case .declined: "declined the call"
        case .withdrew: "withdrew approval"
        case .hungUp: "hung up"
        case .approvalExpired: "approval window expired"
        }
    }
}

nonisolated struct CallTermination: Decodable {
    let by: Person?
    let reason: CallEndReason
}

struct Enrollment: Codable {
    let person: Person
    let server: URL
    let session: String
    let ecdsaEnrolled: Bool
}

nonisolated enum SignatureResult: String, Codable {
    case pending, verified, invalid, missing, expired, unavailable, notChecked

    var title: String {
        switch self {
        case .pending: "Pending"
        case .verified: "Verified"
        case .invalid: "Invalid signature"
        case .missing: "Signature missing"
        case .expired: "Expired"
        case .unavailable: "Unavailable"
        case .notChecked: "Not checked"
        }
    }
}

nonisolated struct ApprovalResult: Decodable, Equatable {
    let mlDsa: SignatureResult
    let ecdsa: SignatureResult
}

nonisolated struct CallState: Decodable {
    var callID: String?
    var initiator: Person?
    var ended = false
    var termination: CallTermination?
    var results: [String: ApprovalResult] = [:]
    var roomAccess = false
    var roomClosurePending: Bool?
    var participantRemovalPending: Bool?
    var changeVersion: String?
    #if DEBUG
    // Local correlation is never decoded from the server.
    var observationID: String?
    var observationEpoch: String?
    private enum CodingKeys: String, CodingKey {
        case callID, initiator, ended, termination, results, roomAccess, roomClosurePending, participantRemovalPending
    }
    #endif
}

nonisolated struct Challenge: Decodable {
    let challengeID: String
    let payload: String
    let expires: Int64

    func validate(callID: String, person: Person, now: Date = Date()) throws {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        // The server issues a 60 s challenge. Allow a small clock offset on issuance only.
        guard expires > milliseconds, expires <= milliseconds + 65_000 else {
            throw ServiceError(error: "Challenge expired")
        }
        guard payload.utf8.count <= 512, UUID(uuidString: challengeID) != nil,
              !callID.isEmpty, callID.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ServiceError(error: "Unknown challenge")
        }
        let prefix = "SecureCom approval v2\nML-DSA-65 required, P-256 ECDSA optional\n\(callID)\n\(person.rawValue)\n\(challengeID)\n\(expires)\n"
        // A 32-byte unpadded base64url nonce has 43 characters and two zero padding bits.
        let bytes = payload.utf8
        guard bytes.count == prefix.utf8.count + 43, bytes.starts(with: prefix.utf8),
              bytes.suffix(43).allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              let last = bytes.last, "AEIMQUYcgkosw048".utf8.contains(last) else {
            throw ServiceError(error: "Unknown challenge")
        }
    }
}
private nonisolated struct Registration: Decodable {
    let session: String
    let ecdsaEnrolled: Bool
}
private nonisolated struct ServiceError: Decodable, LocalizedError {
    static let closureUnconfirmed = "Call ended. Audio server did not confirm room closure."
    let error: String
    // Response text is untrusted, including on a local demo server.
    var errorDescription: String? {
        switch error {
        case "Enter a valid approval server address.": "Enter a valid approval server address."
        case "Setup code invalid or already used": "Check your setup code and selected user. The code may already be used."
        case "This key is already registered to an installation": "This signing key is already registered."
        case "Installation not registered", "This installation is not registered.":
            "This installation is not registered with the approval server."
        case "A call is already active": "A call is already active."
        case "Already approved": "You already approved this call."
        case "Call is no longer active": "This call is no longer active."
        case "Challenge expired", "Replay rejected", "Unknown challenge":
            "This approval request is no longer valid. Try approving again."
        case "ML-DSA-65 signature rejected": "The server couldn’t verify your required ML-DSA-65 signature."
        case "Both approvals required": "Both approvals are required before audio can start."
        case "Audio service not configured": "The audio service is unavailable."
        case "Can’t reach the audio service. Try again.": "Can’t reach the audio service. Try again."
        case Self.closureUnconfirmed: Self.closureUnconfirmed
        case "Please retry later": "Too many requests. Wait 10 seconds and try again."
        case "Service shutting down": "The approval service is shutting down. Try again later."
        default: "The approval service did not accept the request."
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct AudioAttempt: Equatable {
    let callID: String
    let retry: Int
}

private struct LocalCallEnd: Codable {
    let callID: String
    let action: CallEndReason
}

private enum CallAction {
    case register, start, approve, end(CallEndReason)

    var title: String {
        switch self {
        case .register: "Register Installation"
        case .start: "Start Call"
        case .approve: "Approve"
        case .end(let reason): reason.actionTitle
        }
    }
}

@Observable
final class CallModel {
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
    private(set) var closureUnconfirmed = false
    private var failedAction: CallAction?
    private let identity: any CallIdentity
    let audio: any CallAudioClient
    #if DEBUG
    let trace = CallTrace()
    #endif
    private let requestData: (URLRequest) async throws -> (Data, URLResponse)
    private let defaults: UserDefaults
    private static let localEndKey = "SecureCom.lastLocalCallEnd"
    private var stateGeneration = 0
    private var phase: ScenePhase = .active
    private var activation = 0
    private var needsForegroundCheck = false
    private var callRevision = 0
    private var backgroundRevision = 0
    // A saved enrollment or a restored server grant never restores mic intent.
    private var audioIntentCallID: String?
    private var audioRetry = 0
    private var localEnd: LocalCallEnd?
    private var submittingEnd = false

    init(enrollment: Enrollment? = nil, audio: (any CallAudioClient)? = nil,
         defaults: UserDefaults = .standard,
         identity injectedIdentity: (any CallIdentity)? = nil,
         requestData: ((URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.identity = injectedIdentity ?? DeviceIdentity()
        self.audio = audio ?? CallAudio()
        self.defaults = defaults
        if let requestData {
            self.requestData = requestData
        } else {
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
            self.requestData = { try await session.data(for: $0) }
        }
        if let data = defaults.data(forKey: Self.localEndKey) {
            localEnd = try? JSONDecoder().decode(LocalCallEnd.self, from: data)
        }
        #if DEBUG
        if let localEnd { Diagnostics.current?.record(.restoredEnd, call: localEnd.callID) { $0.termination = localEnd.action } }
        #endif
        self.enrollment = enrollment
        checkInstallation()
        (self.audio as? CallAudio)?.checkDisconnect = { [weak self] attempt in
            guard let self, self.audioAttempt == attempt else { return false }
            if !self.busy { await self.refresh() }
            return self.audioAttempt == attempt
        }
        #if DEBUG
        self.audio.trace = { [weak self] attempt, detail, step in
            guard let self, state.callID == attempt.callID, audioRetry == attempt.retry else { return }
            trace.record(.audio, detail, step: audioAttempt == attempt ? step : nil)
        }
        #endif
    }

    func checkInstallation() {
        guard enrollment == nil, !busy else { return }
        do {
            #if DEBUG
            Diagnostics.current?.record(.installation, .started)
            #endif
            enrollment = try identity.enrollment()
            if enrollment == nil { try identity.checkEligibility() }
            #if DEBUG
            Diagnostics.current?.record(.installation, enrollment == nil ? .absent : .restored) { $0.slot = enrollment.map { $0.person == .john ? 1 : 2 } }
            #endif
            installationIssue = nil
            if enrollment != nil {
                code = ""
                message = nil
                #if DEBUG
                trace.fingerprint = identity.signingFingerprint()
                #endif
            }
        } catch {
            #if DEBUG
            Diagnostics.current?.record(.installation, Diagnostics.error(error))
            #endif
            installationIssue = error as? IdentityError ?? .storage
        }
    }

    var active: Bool { state.callID != nil && !state.ended }

    var hasCurrentState: Bool {
        phase == .active && !needsForegroundCheck && hasReceivedState && connectionIssue == nil
    }

    var roomAccessStatus: String {
        guard hasReceivedState else { return "Unknown" }
        let access = state.roomAccess ? "Granted" : "Locked"
        return hasCurrentState ? access : "\(access) (last known)"
    }

    var awaitingEndConfirmation: Bool { active && localEnd?.callID == state.callID }

    var localApprovalVerified: Bool {
        guard let person = enrollment?.person else { return false }
        return state.results[person.rawValue]?.mlDsa == .verified
    }

    var currentAudio: AudioActivity? {
        guard let attempt = audioAttempt, audio.activity?.attempt == attempt else { return nil }
        return audio.activity
    }

    var callConnected: Bool { currentAudio?.isLive == true }

    var audioActionStatus: String {
        if let stop = audio.stopState { return stop == .stopping ? "Stopping…" : "Check mic" }
        if callConnected { return "Connected" }
        if let currentAudio, currentAudio.monitoring {
            return currentAudio.microphonePublished ? "Mic on" : "Mic unavailable"
        }
        return "Connecting…"
    }

    var callHeading: String {
        if awaitingEndConfirmation { return submittingEnd ? "Ending call…" : "Retry ending the call" }
        if !hasCurrentState { return "Checking call status…" }
        if state.ended { return endDescription(for: state) }
        guard active, let person = enrollment?.person else { return "No active call" }
        let peer = person.peer.rawValue
        if !localApprovalVerified {
            return state.initiator == person ? "Approve your call with \(peer)" : "Incoming call from \(peer)"
        }
        if !state.roomAccess { return "Waiting for \(peer) to approve" }
        if needsAudioJoin { return "Join audio with \(peer)" }
        return "Call with \(peer)"
    }

    var approvalGuidance: String? {
        guard active, hasCurrentState, !awaitingEndConfirmation, !state.roomAccess,
              let person = enrollment?.person else { return nil }
        let peer = person.peer.rawValue
        if localApprovalVerified { return "\(peer) has one minute from your approval." }
        let timing = state.results[peer]?.mlDsa == .verified
            ? "Approve within one minute of \(peer)’s approval."
            : "Both must approve within one minute of each other."
        return "\(timing) Audio starts after both approve."
    }

    var endAction: CallEndReason {
        if awaitingEndConfirmation, let localEnd { return localEnd.action }
        if hadPeerAudio { return .hungUp }
        guard !state.roomAccess, let initiator = state.initiator, initiator != enrollment?.person else {
            return .canceled
        }
        return localApprovalVerified ? .withdrew : .declined
    }

    private var audioAuthorized: Bool {
        active && state.roomAccess && localApprovalVerified && !awaitingEndConfirmation
    }

    var needsAudioJoin: Bool { audioAuthorized && audioIntentCallID != state.callID }

    #if DEBUG
    private func recordIntent(_ reason: Cause) {
        Diagnostics.current?.record(.intent, reason, call: state.callID) {
            $0.fresh = hasCurrentState
            $0.intent = audioIntentCallID != nil
            $0.revision = callRevision
        }
    }
    #endif

    func joinAudio() {
        #if DEBUG
        recordIntent(.join)
        #endif
        guard hasCurrentState, !busy, needsAudioJoin, audio.stopState == nil else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        recordTrace(.device, "Join Audio tapped")
        #if DEBUG
        Diagnostics.current?.record(.audioIntent, .explicit, call: state.callID)
        #endif
        audioIntentCallID = state.callID
    }

    var audioAttempt: AudioAttempt? {
        guard audioAuthorized, let callID = state.callID, audioIntentCallID == callID else { return nil }
        return AudioAttempt(callID: callID, retry: audioRetry)
    }

    var audioStatus: String {
        if let stop = audio.stopState { return stop.rawValue }
        if state.ended { return "Ended" }
        if awaitingEndConfirmation {
            return submittingEnd ? "Ending call…" : "Microphone off · end unconfirmed"
        }
        if needsAudioJoin { return "Microphone off · tap Join Audio" }
        return audioAttempt == nil ? "Microphone off" : currentAudio?.status ?? "Starting audio…"
    }

    private func checkAudio(_ attempt: AudioAttempt) async throws {
        try await waitForForeground()
        guard audioAttempt == attempt else { throw CancellationError() }
        guard hasCurrentState else { throw AudioFailure(message: "Check call status and retry audio.") }
    }

    func runAudio(_ attempt: AudioAttempt) async {
        #if DEBUG
        if let log = Diagnostics.current {
            await log.withOperation {
                log.record(.operation, .join, call: attempt.callID) { $0.attempt = attempt.retry }
                await runAudioAttempt(attempt)
                log.record(.completed, .join, call: attempt.callID) { $0.attempt = attempt.retry }
            }
            return
        }
        #endif
        await runAudioAttempt(attempt)
    }

    private func runAudioAttempt(_ attempt: AudioAttempt) async {
        do { try await waitForForeground() } catch {
            #if DEBUG
            Diagnostics.current?.record(.discarded, .foreground, call: attempt.callID)
            #endif
            return
        }
        guard !Task.isCancelled, attempt == audioAttempt else {
            #if DEBUG
            Diagnostics.current?.record(.discarded, Task.isCancelled ? .canceled : .revision, call: attempt.callID)
            #endif
            return
        }
        guard hasCurrentState else {
            #if DEBUG
            Diagnostics.current?.record(.audioIntent, .stale, call: attempt.callID)
            #endif
            audioIntentCallID = nil
            return
        }
        await audio.join(attempt: attempt, beforePublish: {
            try await self.checkAudio(attempt)
        }) {
            try await self.checkAudio(attempt)
            self.recordTrace(.device, "Requesting audio access")
            do {
                let credentials: AudioAccess = try await self.request("token", body: ["callID": attempt.callID])
                try Task.checkCancellation()
                guard self.audioAttempt == attempt else { throw CancellationError() }
                self.recordTrace(.backend, "Issued microphone-only room access")
                return credentials
            } catch {
                #if DEBUG
                if !Task.isCancelled && self.audioAttempt == attempt {
                    self.recordFailure(error, action: "Audio access request", step: .incomingAudio)
                }
                #endif
                throw AudioFailure(message: self.userMessage(error))
            }
        }
    }

    func retryAudio() {
        #if DEBUG
        recordIntent(.retry)
        #endif
        guard hasCurrentState, audioAttempt != nil else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        #if DEBUG
        trace.resetAudio()
        #endif
        recordTrace(.device, "Retry Audio tapped")
        audio.stop()
        audioRetry += 1
    }

    func retryMicrophoneStop() {
        #if DEBUG
        recordIntent(.retryStop)
        #endif
        guard audio.stopState == .unconfirmed else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        audio.stop()
    }

    func register() async {
        #if DEBUG
        if let log = Diagnostics.current {
            await log.withOperation {
                await registerIntent()
            }
            return
        }
        #endif
        await registerIntent()
    }

    private func registerIntent() async {
        #if DEBUG
        recordIntent(.register)
        #endif
        guard enrollment == nil, !busy, installationIssue == nil else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        checkInstallation()
        guard enrollment == nil, installationIssue == nil else { return }
        await perform(.register) {
            let submittedPerson = person
            let address = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: address), Self.allowedServer(url) else {
                throw ServiceError(error: "Enter a valid approval server address.")
            }
            #if DEBUG
            Diagnostics.current?.record(.binding, .submitted) { $0.slot = submittedPerson == .john ? 1 : 2 }
            #endif
            let publicKey = try identity.mlDsaPublicKey()
            var body = [
                "user": submittedPerson.rawValue,
                "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
                "mlDsaPublicKey": publicKey.base64EncodedString(),
                "session": try identity.registrationSession(server: url, person: submittedPerson)
            ]
            if let ecdsa = try? identity.ecdsaPublicKey() {
                body["ecdsaPublicKey"] = ecdsa.base64EncodedString()
            }
            let response: Registration = try await request("register", server: url, body: body)
            guard response.session == body["session"] else { throw IdentityError.invalidBinding }
            recordTrace(.backend, response.ecdsaEnrolled ? "Registered ML-DSA-65 and ECDSA public keys"
                        : "Registered ML-DSA-65 public key · ECDSA unavailable")
            let registered = Enrollment(
                person: submittedPerson, server: url, session: response.session, ecdsaEnrolled: response.ecdsaEnrolled
            )
            try identity.save(registered)
            #if DEBUG
            trace.fingerprint = DeviceIdentity.fingerprint(for: publicKey)
            #endif
            #if DEBUG
            Diagnostics.current?.record(.binding, .saved) { $0.slot = registered.person == .john ? 1 : 2 }
            #endif
            enrollment = registered
            code = ""
        }
    }

    func start() async {
        #if DEBUG
        if let log = Diagnostics.current {
            await log.withOperation {
                await startIntent()
            }
            return
        }
        #endif
        await startIntent()
    }

    private func startIntent() async {
        #if DEBUG
        recordIntent(.start)
        #endif
        guard hasCurrentState, !active else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        await perform(.start) {
            updateState(try await request("call"), startedHere: true)
        }
    }

    func approve() async {
        #if DEBUG
        if let log = Diagnostics.current {
            await log.withOperation {
                await approveIntent()
            }
            return
        }
        #endif
        await approveIntent()
    }

    private func approveIntent() async {
        #if DEBUG
        recordIntent(.approve)
        #endif
        guard hasCurrentState, active, !localApprovalVerified, !awaitingEndConfirmation,
              let callID = state.callID, let enrollment else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        await perform(.approve, step: .approval) {
            let revision = callRevision
            let background = backgroundRevision
            func stillPending() -> Bool {
                revision == callRevision && background == backgroundRevision &&
                    state.callID == callID && self.enrollment?.person == enrollment.person &&
                    active && !awaitingEndConfirmation && !localApprovalVerified
            }
            #if DEBUG
            let started = ContinuousClock.now
            defer {
                if revision == callRevision && background == backgroundRevision {
                    recordSigningTime("Approval attempt including waits", started.duration(to: .now))
                }
            }
            #endif
            let challenge: Challenge = try await request("challenge", body: ["callID": callID])
            #if DEBUG
            Diagnostics.current?.record(.challenge, call: callID) {
                if challenge.expires > 0 { $0.deadline = Int(exactly: challenge.expires) }
                $0.challenge = Diagnostics.current?.alias(challenge.challengeID)
            }
            #endif
            try await waitForForeground()
            guard stillPending(), hasCurrentState, !Task.isCancelled else { throw CancellationError() }
            try challenge.validate(callID: callID, person: enrollment.person)
            #if DEBUG || SC_DEVELOPER_UI
            let expiration = Date(timeIntervalSince1970: Double(challenge.expires) / 1_000)
            trace.record(.backend, "Issued a challenge · expires at \(expiration.formatted(date: .omitted, time: .standard))")
            #endif
            recordTrace(.device, "Requesting approval · \(DeviceIdentity.label)")
            let signatures = try await identity.sign(challenge.payload, includeECDSA: enrollment.ecdsaEnrolled, beforeSigning: {
                guard stillPending() else { throw CancellationError() }
                try await self.waitForForeground()
                guard stillPending() else { throw CancellationError() }
                // The peer may have ended the call while Face ID was waiting.
                #if DEBUG
                Diagnostics.current?.record(.revalidate, .started, call: callID)
                #endif
                await self.refresh()
                #if DEBUG
                Diagnostics.current?.record(.revalidate, stillPending() && self.hasCurrentState && !Task.isCancelled ? .success : .stale, call:callID)
                #endif
                guard stillPending(), self.hasCurrentState, !Task.isCancelled else { throw CancellationError() }
                try challenge.validate(callID: callID, person: enrollment.person)
            }) {
                #if DEBUG
                if stillPending() { self.recordSigningTime($0, $1) }
                #endif
            }
            guard stillPending(), hasCurrentState, !Task.isCancelled else { throw CancellationError() }
            #if DEBUG
            Diagnostics.current?.record(.signatureBytes, .required, call: callID) { $0.bytes = signatures.mlDsa.count }
            if let optional = signatures.ecdsa {
                Diagnostics.current?.record(.signatureBytes, .optional, call: callID) { $0.bytes = optional.count }
            } else {
                Diagnostics.current?.record(.signatureBytes, .unavailable, call: callID)
            }
            #endif
            recordTrace(.device, "ML-DSA-65 signature · \(signatures.mlDsa.count) bytes")
            var body = [
                "callID": callID, "challengeID": challenge.challengeID,
                "mlDsaSignature": signatures.mlDsa.base64EncodedString()
            ]
            if let ecdsa = signatures.ecdsa {
                recordTrace(.device, "ECDSA signature · \(ecdsa.count) bytes")
                body["ecdsaSignature"] = ecdsa.base64EncodedString()
            }
            // A lost response may be confirmed later by polling this same call.
            #if DEBUG
            Diagnostics.current?.record(.audioIntent, .automatic, call: callID)
            #endif
            audioIntentCallID = callID
            updateState(try await request("approve", body: body))
        }
    }

    func endCall() async {
        #if DEBUG
        if let log = Diagnostics.current {
            await log.withOperation {
                await endCallIntent()
            }
            return
        }
        #endif
        await endCallIntent()
    }

    private func endCallIntent() async {
        #if DEBUG
        recordIntent(.end)
        #endif
        guard active, let callID = state.callID else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .unavailable, call: state.callID)
            #endif
            return
        }
        let action = endAction
        await perform(.end(action)) {
            let end = LocalCallEnd(callID: callID, action: action)
            #if DEBUG
            trace.resetAudio()
            #endif
            #if DEBUG
            Diagnostics.current?.record(.binding, .end, call: callID) { $0.termination = action }
            #endif
            localEnd = end
            defaults.set(try JSONEncoder().encode(end), forKey: Self.localEndKey)
            audioIntentCallID = nil
            audio.stop()
            #if DEBUG
            Diagnostics.current?.record(.audioIntent, .cleared, call: callID)
            #endif
            submittingEnd = true
            defer { submittingEnd = false }
            updateState(try await request("hangup", body: [
                "callID": callID,
                "action": action == .hungUp ? "hangup" : "cancel"
            ]))
        }
    }

    var pollID: Int? { enrollment != nil && phase == .active ? activation : nil }

    func sceneChanged(_ newPhase: ScenePhase) {
        guard phase != newPhase else { return }
        #if DEBUG
        if newPhase == .active && phase == .background { Diagnostics.current?.calibrate() }
        Diagnostics.current?.record(.scene, newPhase == .active ? .active : newPhase == .background ? .background : .inactive, call: state.callID)
        #endif
        phase = newPhase
        stateGeneration += 1
        needsForegroundCheck = true
        if phase == .active {
            activation += 1
            checkInstallation()
        }
        if phase == .background {
            backgroundRevision += 1
            // A system prompt only makes the app inactive. A real background
            // transition withdraws pending joins, while live calls can reconnect.
            if audioIntentCallID != nil && currentAudio?.microphonePublished != true && !hadPeerAudio {
                audioIntentCallID = nil
                audio.stop()
                #if DEBUG
                Diagnostics.current?.record(.audioIntent, .background, call: state.callID)
                #endif
            }
        }
    }

    private var hadPeerAudio: Bool {
        guard let callID = state.callID else { return false }
        return audio.establishedCallID == callID
    }

    private func waitForForeground() async throws {
        if phase != .active || needsForegroundCheck {
            #if DEBUG
            Diagnostics.current?.record(.wait, .foreground)
            defer { Diagnostics.current?.record(.resume, .foreground) }
            #endif
            let background = backgroundRevision
            let ready = Observations {
                self.phase == .background || self.backgroundRevision != background ||
                    (self.phase == .active && !self.needsForegroundCheck)
            }
            for await active in ready where active { break }
            guard phase == .active, background == backgroundRevision else { throw CancellationError() }
        }
        try Task.checkCancellation()
    }

    // This endpoint never returns call state. A wakeup is a reason to fetch
    // /state, not a grant. Older servers simply omit the version header.
    private func waitForChange(_ version: String) async throws {
        guard let enrollment else { throw CancellationError() }
        var request = URLRequest(url: enrollment.server.appending(path: "changes"), timeoutInterval: 9)
        request.httpMethod = "POST"
        request.setValue("Bearer \(enrollment.session)", forHTTPHeaderField: "Authorization")
        request.setValue(version, forHTTPHeaderField: "X-SC-Version")
        #if DEBUG
        let logging = Diagnostics.current
        logging?.record(.watch, .started, call: state.callID)
        #endif
        do {
            let (_, reply) = try await requestData(request)
            guard let response = reply as? HTTPURLResponse, response.statusCode == 204 else {
                throw URLError(.badServerResponse)
            }
            #if DEBUG
            let heartbeat = response.value(forHTTPHeaderField: "X-SC-Wake") == "heartbeat"
            logging?.record(.watch, heartbeat ? .heartbeat : .change, call: state.callID)
            #endif
        } catch {
            #if DEBUG
            logging?.record(.watch, Task.isCancelled ? .canceled : Diagnostics.error(error))
            #endif
            throw error
        }
    }

    func poll(_ id: Int) async {
        var reconcile = true
        while !Task.isCancelled && pollID == id {
            if needsForegroundCheck || (reconcile && !busy) { await refresh() }
            reconcile = true
            guard !Task.isCancelled, pollID == id else { return }
            if let version = state.changeVersion, hasCurrentState {
                do {
                    try await waitForChange(version)
                    // An action can already have delivered the matching snapshot.
                    // Re-arm with its version. Any intervening change immediately
                    // wakes the next wait, including changes during this handoff.
                    while busy && !needsForegroundCheck && pollID == id {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    reconcile = !hasCurrentState || state.changeVersion == version
                    continue
                } catch {
                    if Task.isCancelled || pollID != id { return }
                }
            }
            #if DEBUG
            Diagnostics.current?.record(.wait, .poll) { $0.count = id }
            #endif
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            #if DEBUG
            Diagnostics.current?.record(.resume, .poll) { $0.count = id }
            #endif
        }
    }

    func refresh() async {
        guard phase == .active, !Task.isCancelled else { return }
        stateGeneration += 1
        let generation = stateGeneration
        do {
            let updated: CallState = try await request("state")
            guard !Task.isCancelled, generation == stateGeneration else {
                #if DEBUG
                Diagnostics.current?.record(.discarded, Task.isCancelled ? .canceled : .generation) {
                    $0.generation = generation
                    $0.revision = stateGeneration
                }
                #endif
                return
            }
            needsForegroundCheck = false
            updateState(updated)
        } catch {
            guard !Task.isCancelled, generation == stateGeneration else {
                #if DEBUG
                Diagnostics.current?.record(.discarded, Task.isCancelled ? .canceled : .generation) {
                    $0.generation = generation
                    $0.revision = stateGeneration
                }
                #endif
                return
            }
            needsForegroundCheck = false
            let issue = userMessage(error)
            if connectionIssue != issue { recordTrace(.device, "Couldn’t refresh call status") }
            #if DEBUG
            Diagnostics.current?.record(.stale, Diagnostics.error(error), call: state.callID)
            #endif
            connectionIssue = issue
        }
    }

    private func perform(
        _ action: CallAction, step: CallActivityStep? = nil, _ operation: () async throws -> Void
    ) async {
        guard !busy, !Task.isCancelled else {
            #if DEBUG
            Diagnostics.current?.record(.refused, busy ? .busy : .canceled)
            #endif
            return
        }
        #if DEBUG
        Diagnostics.current?.record(.operation, .started, call: state.callID)
        defer { Diagnostics.current?.record(.completed) }
        #endif
        let revision = callRevision
        let background = backgroundRevision
        busy = true
        stateGeneration += 1
        message = nil
        failedAction = nil
        defer { busy = false }
        recordTrace(.device, "\(action.title) tapped", step: step)
        do { try await operation() }
        catch {
            #if DEBUG
            Diagnostics.current?.record(.failed, Diagnostics.error(error))
            if Task.isCancelled || error is CancellationError || revision != callRevision {
                Diagnostics.current?.record(.discarded, revision != callRevision ? .revision : .canceled)
            } else if case .approve = action, background != backgroundRevision {
                Diagnostics.current?.record(.discarded, .background)
            }
            #endif
            guard !Task.isCancelled, !(error is CancellationError), revision == callRevision else { return }
            if case .approve = action, background != backgroundRevision { return }
            if case .register = action, let issue = error as? IdentityError, issue != .pendingMismatch {
                installationIssue = issue
                return
            }
            #if DEBUG
            recordFailure(error, action: action.title, step: step == .approval ? .verification : nil)
            #endif
            if case .end = action, (error as? ServiceError)?.error == ServiceError.closureUnconfirmed {
                closureUnconfirmed = true
            } else {
                failedAction = action
                message = userMessage(error)
                if error is URLError {
                    switch action {
                    case .register: break
                    case .start: message = "Couldn’t confirm call start. Try again."
                    case .approve: message = "Couldn’t confirm approval. Try again."
                    case .end: message = "Call end unconfirmed. Retry to end the call."
                    }
                }
            }
            // Record the failure first so a successful recovery cannot be overwritten.
            if enrollment != nil, !(error is IdentityError) { await refresh() }
        }
    }

    private func recordTrace(
        _ source: TraceSource, _ detail: @autoclosure () -> String, step: CallActivityStep? = nil
    ) {
        #if DEBUG
        trace.record(source, detail(), step: step)
        #endif
    }

    private func updateState(_ updated: CallState, startedHere: Bool = false) {
        #if DEBUG
        recordCallChanges(updated, startedHere: startedHere)
        #endif
        let changedCall = updated.callID != state.callID
        if changedCall || updated.ended != state.ended { callRevision += 1 }
        stateGeneration += 1
        let previousAttempt = audioAttempt
        state = updated
        if changedCall || updated.ended || (previousAttempt != nil && !audioAuthorized) {
            audioIntentCallID = nil
        }
        if let previousAttempt, previousAttempt != audioAttempt { audio.stop() }
        if active && !updated.roomAccess && !awaitingEndConfirmation {
            (audio as? CallAudio)?.prepare()
        }
        hasReceivedState = true
        if connectionIssue != nil {
            recordTrace(.device, "Approval service connection restored")
            connectionIssue = nil
        }
        // Older servers omit this field. An ended call alone doesn't confirm media cleanup.
        if changedCall { closureUnconfirmed = false }
        if let pending = updated.roomClosurePending { closureUnconfirmed = pending }
        #if DEBUG
        Diagnostics.current?.record(.applied, call: updated.callID) { event in
            event.state(updated, person: enrollment?.person)
            event.appliedRequest = updated.observationEpoch == event.epoch ? updated.observationID : nil
            event.revision = callRevision
            event.generation = stateGeneration
            event.fresh = hasCurrentState
            event.intent = audioIntentCallID != nil
        }
        #endif
        guard let failedAction else { return }
        let resolved: Bool
        switch failedAction {
        case .register: resolved = enrollment != nil
        case .start: resolved = active
        case .approve: resolved = !active || localApprovalVerified
        case .end: resolved = !active
        }
        if changedCall || resolved {
            self.failedAction = nil
            message = nil
        }
    }

    private func endDescription(for state: CallState) -> String {
        guard let ending = state.termination else { return "Call ended" }
        if ending.reason == .approvalExpired { return "Approval window expired" }
        guard let by = ending.by else { return "Call ended" }
        let subject = by == enrollment?.person ? "You" : by.rawValue
        return "\(subject) \(ending.reason.outcome)"
    }

    #if DEBUG
    private func recordSigningTime(_ label: String, _ duration: Duration) {
        trace.record(.device, "\(label) · \(duration.traceMilliseconds) ms")
    }

    private func recordApprovalRequest(_ route: String, _ requestBytes: Int, response: HTTPURLResponse?,
                                       _ responseBytes: Int, _ duration: Duration) {
        trace.record(.device, "\(route.capitalized) HTTP round trip · \(duration.traceMilliseconds) ms · \(requestBytes) B sent · \(responseBytes) B received")
        guard let metrics = response?.value(forHTTPHeaderField: "Server-Timing") else { return }
        for metric in metrics.split(separator: ",") {
            let fields = metric.trimmingCharacters(in: .whitespaces).components(separatedBy: ";dur=")
            guard fields.count == 2, let milliseconds = Double(fields[1]), milliseconds.isFinite, milliseconds >= 0 else { continue }
            let label: String
            switch fields[0] {
            case "mldsa65": label = "ML-DSA-65"
            case "ecdsa": label = "ECDSA"
            default: continue
            }
            trace.record(.backend, "\(label) decode + verify · \(String(format: "%.3f", milliseconds)) ms")
        }
    }

    private func recordCallChanges(_ updated: CallState, startedHere: Bool) {
        let sameCall = updated.callID == state.callID
        if !sameCall { trace.beginCall() }
        if !sameCall, updated.callID != nil, !updated.ended {
            trace.record(.backend, startedHere ? "Created call · waiting for approvals"
                : "Active call detected · checking approvals", step: .room)
        }
        let waitingForLocalApproval = enrollment.map { updated.results[$0.person.rawValue]?.mlDsa == .pending } ?? false
        for participant in Person.allCases {
            let result = updated.results[participant.rawValue]
            let previous = sameCall ? state.results[participant.rawValue] : nil
            guard let result, result != previous else { continue }
            let isLocal = participant == enrollment?.person
            let subject = isLocal ? "Your" : "\(participant.rawValue)’s"
            let outcome: String
            switch result.mlDsa {
            case .verified: outcome = "signature verified"
            case .expired: outcome = "challenge expired"
            case .invalid: outcome = "signature rejected"
            case .missing: outcome = "signature missing"
            case .pending where previous != nil: outcome = "approval pending"
            default: continue
            }
            let showInActivity = isLocal || (result.mlDsa == .verified && waitingForLocalApproval)
            trace.record(.backend, "\(subject) ML-DSA-65 \(outcome)", step: showInActivity ? .verification : nil)
            if result.ecdsa != .pending && result.ecdsa != .notChecked {
                trace.record(.backend, "\(subject) ECDSA · \(result.ecdsa.title)")
            }
        }
        if updated.ended && (!sameCall || !state.ended) {
            trace.revokeApprovals(outcome: endDescription(for: updated))
        } else if updated.roomAccess && (!sameCall || !state.roomAccess) {
            trace.record(.backend, "Both verified · room granted", step: .room)
        } else if state.roomAccess && !updated.roomAccess {
            trace.record(.backend, "Room access locked")
        }
        if updated.callID == nil && state.callID != nil {
            trace.record(.backend, "No active call reported")
        }
    }

    private func recordFailure(_ error: Error, action: String, step: CallActivityStep? = nil) {
        if let identityError = error as? IdentityError {
            trace.record(.device, identityError.errorDescription ?? "Signing failed", step: step)
        } else if let serviceError = error as? ServiceError {
            // Only known values are displayed here. Never copy arbitrary response text into the trace.
            let detail: String
            switch serviceError.error {
            case "Replay rejected": detail = "Rejected a replayed challenge"
            case "Unknown challenge": detail = "Rejected an unknown challenge"
            case "Challenge expired": detail = "Rejected an expired challenge"
            case "ML-DSA-65 signature rejected": detail = "Rejected the required ML-DSA-65 signature"
            case "Setup code invalid or already used": detail = "Enrollment declined · invalid or used setup code"
            case "Both approvals required": detail = "Audio access denied · waiting for both approvals"
            case "Can’t reach the audio service. Try again.": detail = "Couldn’t reach the audio service"
            case "Call is no longer active": detail = "Call is no longer active"
            case ServiceError.closureUnconfirmed:
                detail = "Call ended · audio server did not confirm room closure"
            case "A call is already active": detail = "A call is already active"
            case "Enter a valid approval server address.":
                trace.record(.device, "Invalid approval server address", step: step)
                return
            default:
                trace.record(.device, "\(action) failed · unexpected approval service response", step: step)
                return
            }
            trace.record(.backend, detail, step: step)
        } else if error is URLError {
            trace.record(.device, "\(action) failed · approval service unreachable", step: step)
        } else {
            trace.record(.device, "\(action) failed", step: step)
        }
    }
    #endif

    private func request<Value: Decodable>(
        _ route: String, server: URL? = nil, body: [String: String] = [:]
    ) async throws -> Value {
        guard let server = server ?? enrollment?.server else {
            throw ServiceError(error: "This installation is not registered.")
        }
        var request = URLRequest(url: server.appending(path: route), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let session = enrollment?.session {
            request.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
        }
        let encodedBody = try JSONEncoder().encode(body)
        request.httpBody = encodedBody
        let revision = callRevision
        let background = backgroundRevision
        #if DEBUG
        let started = ContinuousClock.now
        #endif
        #if DEBUG
        let log = Diagnostics.current
        let link = log?.link(&request, server: server)
        let original = body["callID"] ?? (route == "state" ? state.callID : nil)
        let generation = stateGeneration
        func stamp(_ kind: RunEventKind, _ reason: Cause? = nil, status: Int? = nil, bytes: Int? = nil,
                   result: CallState? = nil) {
            log?.record(kind, reason, call: result == nil ? original : result?.callID) {
                $0.route = Endpoint(rawValue: route) ?? .other
                $0.req = link
                $0.status = status
                $0.bytes = bytes
                $0.generation = generation
                $0.revision = revision
                if let result { $0.state(result, person: enrollment?.person) }
            }
        }
        stamp(.send, bytes: encodedBody.count)
        let data: Data, response: URLResponse
        do { (data, response) = try await requestData(request) }
        catch {
            stamp(.transport, Diagnostics.error(error))
            throw error
        }
        stamp(.response, status: (response as? HTTPURLResponse)?.statusCode, bytes: data.count)
        if Task.isCancelled { stamp(.discarded, .canceled) }
        else if route != "register" && route != "state" {
            if revision != callRevision { stamp(.discarded, .revision) }
            else if (route == "challenge" || route == "approve") && background != backgroundRevision {
                stamp(.discarded, .background)
            }
        }
        #else
        let (data, response) = try await requestData(request)
        #endif
        try Task.checkCancellation()
        if route != "register" && route != "state" {
            guard revision == callRevision else { throw CancellationError() }
            if route == "challenge" || route == "approve" {
                guard background == backgroundRevision else { throw CancellationError() }
            }
        }
        #if DEBUG
        if route == "challenge" || route == "approve" {
            recordApprovalRequest(route, encodedBody.count, response: response as? HTTPURLResponse,
                                  data.count, started.duration(to: .now))
        }
        #endif
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else {
            throw (try? JSONDecoder().decode(ServiceError.self, from: data))
                ?? ServiceError(error: "The approval service did not accept the request.")
        }
        var value: Value
        do { value = try JSONDecoder().decode(Value.self, from: data) }
        catch {
            #if DEBUG
            stamp(.failed, .decode)
            #endif
            throw error
        }
        if var snapshot = value as? CallState,
           let version = response.value(forHTTPHeaderField: "X-SC-Version"),
           UUID(uuidString: version) != nil {
            snapshot.changeVersion = version
            if let updated = snapshot as? Value { value = updated }
        }
        #if DEBUG
        stamp(.decoded, result: value as? CallState)
        if let link, var state = value as? CallState {
            state.observationID = link
            state.observationEpoch = log?.epoch
            if let correlated = state as? Value { return correlated }
        }
        #endif
        return value
    }

    static func allowedServer(_ url: URL) -> Bool {
        DeploymentPolicy.allowsApproval(url)
    }

    private func userMessage(_ error: Error) -> String {
        if let error = error as? ServiceError { return error.localizedDescription }
        if let error = error as? IdentityError { return error.errorDescription ?? "Signing failed." }
        if error is URLError {
            return enrollment == nil ? "Can’t reach the approval server. Check the address and connection."
                                     : "Can’t reach the approval server. Check your connection."
        }
        return "SecureCom couldn’t complete the request."
    }
}
