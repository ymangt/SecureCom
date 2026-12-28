import SwiftUI

/// Both layouts use the same gates and capture the same rendered call ID.
struct CallPresentation {
    let model: CallModel
    let person: Person
    var peer: String { person.peer.rawValue }
    private var current: Bool { model.active && model.hasCurrentState && !model.awaitingEndConfirmation }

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

        var optionalStatus: String { current ? result?.ecdsa.title ?? "Unknown" : status }

        var evidence: String {
            guard current else { return status }
            return "Required ML-DSA-65 · \(status). Optional ECDSA · \(optionalStatus)."
        }
    }

    func approval(_ owner: Person) -> Approval {
        Approval(owner: owner, result: model.state.results[owner.rawValue], current: current,
                 checking: current && owner == person && model.approvalInProgress)
    }

    var approvalExpiry: ContinuousClock.Instant? {
        current && !model.state.roomAccess ? model.state.estimatedApprovalExpiry : nil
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
        if model.stop == .retry { return "Call shutdown unconfirmed" }
        if model.stop == .stopping { return "Stopping…" }
        if model.awaitingEndConfirmation { return "Ending call…" }
        if model.orphaned { return "This call cannot resume securely" }
        if !model.hasReceivedState { return "Checking call status…" }
        if !model.hasCurrentState { return "Call status out of date" }
        if model.state.ended { return model.endDescription }
        if !model.active { return model.peerVerified ? "Ready to call \(peer)" : "Verify \(peer)’s phone" }
        if !model.peerVerified { return "Phone unverified" }
        switch model.stage {
        case .authorizing: return "Approving…"
        case .submitting: return "Checking approval…"
        case .waiting where !model.state.roomAccess: return "Waiting for \(peer)"
        case .waiting, .securing: return "Securing call"
        case .accepted: return "Peer acceptance verified"
        case .idle: return model.state.initiator == person ? "Calling \(peer)" : "\(peer) is calling"
        }
    }

    var subtitle: String {
        if model.orphaned { return "End this call and start a new one. Both phones must approve again." }
        if model.active && !model.peerVerified { return "End the call and compare installation numbers first." }
        if model.audioPhase != .off { return "\(peer)’s phone verified" }
        if current && model.peerVerified { return "\(peer)’s phone verified · Microphone off" }
        return "You · \(person.rawValue) · \(DeviceIdentity.label)"
    }

    var room: String {
        guard model.hasCurrentState, !model.awaitingEndConfirmation else { return "Unconfirmed" }
        return model.state.roomAccess ? "Both approved" : "Locked"
    }
    var revocation: String? { model.state.ended ? "Approvals revoked" : nil }
    var audioDescription: String {
        if model.audioPhase != .off {
            if model.stop == .retry { return "Microphone stop unconfirmed" }
            if model.stop == .stopping { return "Stopping microphone…" }
        }
        switch model.audioPhase {
        case .off: return "Microphone off · Audio unavailable"
        case .joining: return "Microphone off · Checking protected audio"
        case .starting: return "Starting microphone…"
        case .running: return "Microphone on · Checking audio"
        case .retiring: return "Stopping microphone…"
        }
    }

    var endTitle: String {
        if model.awaitingEndConfirmation { return model.submittingEnd ? "Ending…" : "Retry Ending Call" }
        if model.endAction == .hungUp { return model.endAction.actionTitle }
        if model.state.roomAccess || model.orphaned { return "End Call" }
        return model.endAction.actionTitle
    }

    var notices: [String] {
        if model.audioPhase != .off { return ["The service can see call activity."] }
        if model.active {
            return ["This call checks both phones. Audio stays off.", "The service can see call activity."]
        }
        if model.peerVerified { return ["\(peer)’s phone verified. Audio stays off."] }
        return ["Compare all 16 groups with \(peer) through a trusted channel before calling."]
    }

    var announcements: [String] { [heading, audioDescription] + warnings.map(\.text) }
    func newAnnouncements(previous: [String], next: [String]) -> [String] {
        next.filter { !previous.contains($0) }
    }

    struct Warning: Identifiable, Equatable {
        let id: String
        let text: String
    }

    var warnings: [Warning] {
        var items: [Warning] = []
        if let issue = model.connectionIssue { items.append(.init(id: "connection-issue", text: issue)) }
        if model.pairingWarning {
            items.append(.init(id: "pair-warning", text: "Installation changed. Compare both phones again."))
        }
        if model.state.roomClosurePending == true {
            items.append(.init(id: "room-closure-warning", text: "Audio room closure unconfirmed"))
        }
        if model.state.participantRemovalPending == true {
            items.append(.init(id: "participant-removal-warning", text: "Audio participant removal unconfirmed"))
        }
        if let message = model.message { items.append(.init(id: "call-error", text: message)) }
        return items
    }
}

struct CallControls: View {
    let call: CallPresentation
    @AccessibilityFocusState private var focus: Bool
    @State private var presenting = false

    var body: some View {
        let model = call.model
        let rendered = model.state.callID
        VStack(spacing: 10) {
            if model.stop == .retry {
                Button("Retry Call Shutdown", action: model.retryStop)
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityHint("Closes the previous call on this phone. Audio stays off.")
                    .accessibilityIdentifier("retry-stop")
            }
            if model.active, let rendered {
                if model.canApprove {
                    Button("Approve") {
                        guard model.state.callID == rendered else { return }
                        #if DEBUG || SC_CAPTURE
                        Diagnostics.current?.record(.tap, .approve, call: rendered)
                        #endif
                        model.approveIntent(rendered)
                    }
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityHint("Approves this call. Audio stays off.")
                    .accessibilityIdentifier("approve-call")
                }
                Button(call.endTitle) {
                    guard model.state.callID == rendered else { return }
                    #if DEBUG || SC_CAPTURE
                    Diagnostics.current?.record(.tap, .end, call: rendered)
                    #endif
                    model.endCall(rendered)
                }
                .buttonStyle(CallButtonStyle(kind: model.canApprove ? .secondary : .end))
                .disabled(model.submittingEnd)
                .accessibilityHint("Stops the attempt on this phone and asks the service to end the call.")
                .accessibilityIdentifier("end-call")
            } else if model.hasReceivedState, model.stop == nil {
                if model.peerVerified {
                    Button("Start call with \(call.peer)") {
                        #if DEBUG || SC_CAPTURE
                        Diagnostics.current?.record(.tap, .start, call: rendered)
                        #endif
                        Task { await model.start() }
                    }
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityIdentifier("start-call")
                    .accessibilityFocused($focus)
                    .disabled(!model.canStart)
                } else {
                    Button("Verify \(call.peer)’s phone") {
                        model.showVerification()
                        presenting = model.verification != nil
                    }
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityIdentifier("verify-peer")
                    .accessibilityFocused($focus)
                    .disabled(!model.canPair)
                }
            }
        }
        .sheet(isPresented: $presenting, onDismiss: {
            model.dismissVerification()
            focus = true
        }) {
            if let verification = model.verification {
                PeerVerificationView(model: verification) { presenting = false }
            }
        }
        .onChange(of: model.verification == nil) { _, finished in
            if finished { presenting = false }
        }
    }
}
