import Foundation

/// Reads the shared session. No cached grants, audio samples or independent call lifecycle.
struct CallPresentation {
    let model: CallModel
    let person: Person
    var microphoneDenied = false

    var peer: String { person.peer.rawValue }

    private var current: Bool {
        model.active && model.hasCurrentState && !model.awaitingEndConfirmation
    }

    var bothPassed: Bool {
        model.state.bothApproved
    }

    var inconsistentGrant: Bool { current && model.state.roomAccess != bothPassed }

    var grantInSubtitle: Bool {
        current && bothPassed && model.state.roomAccess && model.audioAuthorizationIssue == nil &&
            !model.needsAudioJoin && microphone != .published
    }

    struct Approval {
        let owner: Person
        let result: ApprovalResult?
        let current: Bool
        let checking: Bool

        var verified: Bool { current && result?.mlDsa == .verified }
        var status: String {
            guard current else { return "Unconfirmed" }
            return checking ? "Checking…" : result?.mlDsa.title ?? "Unknown"
        }

        var evidence: String {
            guard current else { return status }
            return "Required ML-DSA-65 · \(status). Optional ECDSA · \(result?.ecdsa.title ?? "Unknown")."
        }
    }

    func approval(_ owner: Person) -> Approval {
        Approval(owner: owner, result: model.state.results[owner.rawValue], current: current,
                 checking: current && owner == person && model.approvalInProgress)
    }

    enum Microphone: Equatable {
        case off, published, pending(String), stopping(MicrophoneStop)

        var status: String {
            switch self {
            case .off: "Off"
            case .published: "On"
            case .pending(let detail): detail
            case .stopping(let stop): stop.rawValue
            }
        }
    }

    var microphone: Microphone {
        if let stop = model.audio.stopState { return .stopping(stop) }
        guard model.audioAttempt != nil else { return .off }
        let activity = model.currentAudio
        if let activation = activity?.activation { return .pending(activation.rawValue) }
        if activity?.paused == true { return .off }
        return activity?.microphonePublished == true ? .published : .pending(model.audioStatus)
    }

    var microphoneAnnouncement: String? {
        switch microphone {
        case .off: resumeNotice
        case .pending: model.currentAudio?.activation?.rawValue
        case .published: "Your mic is on"
        case .stopping(let stop): stop.rawValue
        }
    }

    var liveAttempt: AudioAttempt? {
        guard current, bothPassed, model.state.roomAccess, microphone == .published,
              model.callConnected else { return nil }
        return model.audioAttempt
    }

    private var confirmingRecovery: Bool {
        current && !inconsistentGrant && model.awaitingRecovery && microphone == .published
    }

    // Only discrete changes belong here. Packet counts and the clock never drive speech.
    var announcements: [String] {
        var messages: [String] = []
        if let notice = microphoneAnnouncement { messages.append(notice) }
        if confirmingRecovery { messages.append("Confirming recovery") }
        if liveAttempt != nil { messages.append(heading) }
        if model.audio.stopState == nil, model.currentAudio?.canRetry == true {
            messages.append(audioDescription)
        }
        if model.awaitingEndConfirmation && !model.busy { messages.append("Call end unconfirmed. Retry Ending Call.") }
        if model.state.ended && model.hasCurrentState { messages.append(heading) }
        for warning in warnings where !messages.contains(warning.text) { messages.append(warning.text) }
        return messages
    }

    func newAnnouncements(previous: [String], next: [String]) -> [String] {
        var changes = next.filter { !previous.contains($0) }
        if microphone == .off, resumeNotice == nil,
           previous.contains(MicrophoneStop.unconfirmed.rawValue) || previous.contains(MicrophoneStop.stopping.rawValue) {
            changes.insert("Microphone off", at: 0)
        }
        return changes
    }

    var audioDescription: String {
        if microphone == .published {
            if confirmingRecovery { return "Mic on · Confirming recovery. \(peer) may already hear you." }
            return model.callConnected ? "Mic on · Receiving audio" : "Mic on. \(peer) may already hear you."
        }
        if microphone == .off && !model.hasCurrentState { return "Microphone off" }
        if primary == .settings { return "Microphone access is off." }
        return model.audioStatus
    }

    var approvalExpiry: ContinuousClock.Instant? {
        guard current, !model.state.roomAccess, !model.approvalInProgress,
              model.localApprovalVerified != approval(person.peer).verified else { return nil }
        return model.state.estimatedApprovalExpiry
    }

    func approvalCountdown(until expiry: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> String {
        let timing = Self.countdown(until: expiry, now: now)
        guard expiry > now else { return timing }
        return model.localApprovalVerified ? "\(peer) has \(timing)" : "You have \(timing)"
    }

    static func countdown(until expiry: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> String {
        guard expiry > now else { return "Checking approval status…" }
        let remaining = (expiry - now).components
        let seconds = remaining.seconds + (remaining.attoseconds > 0 ? 1 : 0)
        return seconds == 1 ? "1 second left to approve" : "\(seconds) seconds left to approve"
    }

    var heading: String {
        // A new process has no local audio history, even if this call was already live.
        if model.hasCurrentState, model.state.ended, bothPassed,
           let ending = model.state.termination, ending.reason == .canceled, let by = ending.by {
            return by == person ? "You ended the call" : "\(by.rawValue) ended the call"
        }
        guard current else { return model.callHeading }
        if liveAttempt != nil { return "Live with \(peer)" }
        if model.currentAudio?.paused == true && microphone == .off { return "Waiting for \(peer)" }
        if microphone == .published { return "Your mic is on" }
        if inconsistentGrant { return "Call with \(peer)" }
        if model.approvalInProgress { return "Approving…" }
        if !model.localApprovalVerified {
            if model.state.initiator == person.peer { return "\(peer) is calling" }
            if model.state.initiator == nil { return "Call with \(peer)" }
        }
        return model.callHeading
    }

    var subtitle: String {
        if !model.hasReceivedState || (!model.active && !model.state.ended) {
            return "You · \(person.rawValue) · \(DeviceIdentity.label)"
        }
        guard model.hasCurrentState else { return "Last known call with \(peer)" }
        if model.state.ended {
            let ending = model.state.termination
            if ending?.reason == .reconnectExpired { return "Audio couldn’t reconnect in time." }
            if ending?.reason == .approvalExpired { return "The second approval didn’t arrive in time." }
            return ending?.by == nil ? "Call with \(peer)" : "Call ended"
        }
        if liveAttempt != nil { return "Mic on · Receiving audio" }
        if model.awaitingEndConfirmation || inconsistentGrant || model.approvalInProgress || model.audioAuthorizationIssue != nil {
            return "Call with \(peer)"
        }
        if let resumeNotice { return resumeNotice }
        if confirmingRecovery { return model.audioStatus }
        if microphone == .published, (model.currentAudio?.receivedPackets ?? 0) > 0 {
            return "Mic on · Checking incoming audio"
        }
        if microphone == .published { return "Waiting for audio from \(peer)" }
        if grantInSubtitle { return "Room access granted" }
        if model.needsAudioJoin { return "Both approvals verified" }
        if model.localApprovalVerified { return model.approvalGuidance ?? "" }
        return approval(person.peer).verified
            ? "Approve within 1 minute of \(peer)’s approval."
            : "Both must approve within one minute of each other."
    }

    var room: String {
        if model.awaitingEndConfirmation {
            return model.state.roomAccess ? "Granted (last known)" : "Locked (last known)"
        }
        return model.roomAccessStatus
    }

    var revocation: String? {
        guard model.state.ended, model.hasCurrentState, !model.state.roomAccess else { return nil }
        if bothPassed { return "Both approvals ended." }
        if model.localApprovalVerified { return "Your approval was revoked." }
        if model.state.results[peer]?.mlDsa == .verified { return "\(peer)’s approval was revoked." }
        return nil
    }

    enum Action: String {
        case approve = "Approve", join = "Join Audio", retry = "Retry Audio", settings = "Open Settings"
    }

    var primary: Action? {
        guard model.active, !model.awaitingEndConfirmation, !inconsistentGrant else { return nil }
        if !model.localApprovalVerified { return .approve }
        if model.needsAudioJoin { return microphoneDenied ? .settings : .join }
        if model.audio.stopState == nil && model.currentAudio?.canRetry == true {
            return microphoneDenied ? .settings : .retry
        }
        return nil
    }

    var endTitle: String {
        if model.awaitingEndConfirmation { return "Retry Ending Call" }
        // Publication can precede the first peer packet. Only the model chooses the request reason.
        if microphone == .published || model.endAction == .hungUp { return "Hang Up" }
        if model.state.roomAccess && bothPassed { return "End Call" }
        return model.endAction.actionTitle
    }

    var resumeNotice: String? {
        guard current, bothPassed, model.state.roomAccess, model.currentAudio?.paused == true,
              microphone == .off else { return nil }
        return "Your mic is off. It can turn back on automatically when \(peer)’s audio returns."
    }

    static let settingsHelp = "In Settings, go to Apps → SecureCom and turn on Microphone."

    var notices: [String] {
        guard current, microphone != .published || liveAttempt != nil else { return [] }
        let service = "The call service can access audio."
        if primary == .approve { return ["Approving can turn on your mic.", service] }
        if primary == .settings { return [Self.settingsHelp, service] }
        if primary == .join { return ["Joining audio turns on your mic.", service] }
        if primary == .retry { return ["Retrying can turn on your mic.", service] }
        return [service]
    }

    struct Warning: Identifiable, Equatable {
        let id: String
        let text: String
    }

    var warnings: [Warning] {
        var items: [Warning] = []
        if let issue = model.audioAuthorizationIssue {
            items.append(Warning(id: "audio-authorization", text: issue.rawValue))
        }
        if let issue = model.connectionIssue {
            let status = model.hasReceivedState ? "Approval status out of date." : "Call status unknown."
            let detail = model.awaitingEndConfirmation ? "Checking call status automatically." : "\(issue) Checking again automatically."
            items.append(Warning(id: "connection-issue", text: "\(status) \(detail)"))
        }
        if inconsistentGrant || (model.hasCurrentState && model.state.ended && model.state.roomAccess) {
            items.append(Warning(id: "room-mismatch", text: "Room access and approval status disagree."))
        }
        if model.closureUnconfirmed {
            items.append(Warning(id: "room-closure-warning", text: "Audio room closure unconfirmed"))
        }
        if model.state.participantRemovalPending == true {
            items.append(Warning(id: "participant-removal-warning", text: "Audio participant removal unconfirmed"))
        }
        if model.audio.stopState != nil, let audio = model.currentAudio, audio.canRetry {
            items.append(Warning(id: "audio-error", text: audio.status))
        }
        if let message = model.message { items.append(Warning(id: "call-error", text: message)) }
        return items
    }
}
