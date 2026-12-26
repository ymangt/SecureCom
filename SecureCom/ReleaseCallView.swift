import SwiftUI
import AVFAudio

struct ReleaseCallView: View {
    let model: CallModel
    let person: Person
    @State private var expandedAttempt: AudioAttempt?
    @Environment(\.dynamicTypeSize) private var size
    private var type = CallType()
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var microphoneDenied = AVAudioApplication.shared.recordPermission == .denied

    init(model: CallModel, person: Person) {
        self.model = model
        self.person = person
    }

    private var call: CallPresentation {
        CallPresentation(model: model, person: person, microphoneDenied: microphoneDenied)
    }

    var body: some View {
        GeometryReader { proxy in
            let insets = CallStyle.Insets(compact: proxy.size.width < 360)
            let roomy = proxy.size.height >= 680 && size < .xxLarge
            // At very large sizes a fixed footer can cover the entire status viewport.
            // Keep cleanup and local stop controls ahead of a new call in reading order.
            let cleanup = !model.active && (model.audio.stopState != nil || model.closureUnconfirmed
                || model.state.participantRemovalPending == true)
            let scrollActions = size.isAccessibilitySize || proxy.size.height < 420 || cleanup
            VStack(spacing: 0) {
                status(insets: insets, roomy: roomy, scrollActions: scrollActions)
                if !scrollActions { footer(insets: insets, roomy: roomy) }
            }
        }
        .background(CallStyle.canvas.ignoresSafeArea())
        .font(.system(size: type.row))
        .foregroundStyle(CallStyle.ink)
        #if SC_CAPTURE
        .onChange(of: model.state.ended && !model.busy && model.hasCurrentState) { _, enabled in
            if enabled {
                Diagnostics.current?.record(.callReady, .confirmed, call: model.state.callID)
            }
        }
        .onChange(of: model.callHeading + model.audioStatus, initial: true) {
            model.recordAudioRender()
        }
        #endif
        .onChange(of: phase) {
            if phase == .active { microphoneDenied = AVAudioApplication.shared.recordPermission == .denied }
        }
        .onChange(of: model.currentAudio?.canRetry) {
            microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
        }
        .onChange(of: call.liveAttempt) { expandedAttempt = nil }
        .onChange(of: call.announcements) { previous, next in
            let changed = call.newAnnouncements(previous: previous, next: next)
            if !changed.isEmpty {
                AccessibilityNotification.Announcement(changed.joined(separator: ". ")).post()
            }
        }
    }

    @ViewBuilder private func footer(insets: CallStyle.Insets, roomy: Bool) -> some View {
        if model.hasReceivedState {
            actions
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: roomy ? 122 : nil, alignment: .top)
                .padding(.top, roomy ? 0 : 12)
                .padding(.horizontal, insets.action)
                .padding(.bottom, roomy ? 28 : 12)
                .frame(maxWidth: 480)
        }
    }

    private func status(insets: CallStyle.Insets, roomy: Bool, scrollActions: Bool) -> some View {
        GeometryReader { proxy in
            let noticesFirst = !roomy && call.primary != nil
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(reserveSpace: roomy)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, insets.body)
                        .padding(.bottom, roomy ? 30 : 24)

                    // Keep the microphone disclosure ahead of the tall approval rows at large sizes.
                    if noticesFirst { notices(insets: insets, roomy: roomy) }
                    if let attempt = call.liveAttempt {
                        LiveApprovals(call: call, expanded: expandedAttempt == attempt) {
                            expandedAttempt = expandedAttempt == attempt ? nil : attempt
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, insets.compact ? insets.group : 20)
                    } else if model.active || model.state.ended {
                        CallStatusGroup(call: call)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, insets.group)
                    } else if model.hasReceivedState {
                        Text(model.audioStatus)
                            .accessibilityIdentifier("call-audio-status")
                            .padding(.horizontal, insets.body)
                    }
                    feedback
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, insets.body)

                    Spacer(minLength: 24)
                    if !noticesFirst { notices(insets: insets, roomy: roomy) }
                    if scrollActions { footer(insets: insets, roomy: roomy) }
                }
                .padding(.top, roomy ? 63 : 16)
                .frame(maxWidth: 480, minHeight: proxy.size.height, alignment: .topLeading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollEdgeEffectHidden()
            .id(model.state.callID)
            .id(model.state.ended)
            .id(call.resumeNotice != nil)
        }
    }

    @ViewBuilder private func notices(insets: CallStyle.Insets, roomy: Bool) -> some View {
        if !call.notices.isEmpty {
            VStack(alignment: .leading, spacing: roomy ? 0 : 8) {
                ForEach(call.notices, id: \.self) { note in
                    Text(note).frame(minHeight: 26)
                }
            }
            .frame(minHeight: roomy ? 52 : nil, alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, insets.body)
            .padding(.bottom, roomy ? 48 : 24)
        }
    }

    private func header(reserveSpace: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(call.heading)
                .font(.system(size: type.title, weight: .heavy))
                .frame(minHeight: 48)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("call-heading")
            Group {
                if call.liveAttempt != nil {
                    HStack(alignment: .top, spacing: 8) {
                        CallIcon(kind: .micOn)
                        Text(call.subtitle)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(model.audioStatus)
                    .accessibilityIdentifier("call-audio-status")
                } else if let expiry = call.approvalExpiry {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(call.approvalCountdown(until: expiry))
                            .monospacedDigit()
                            .accessibilityIdentifier("approval-countdown")
                    }
                } else {
                    Text(call.subtitle)
                        .accessibilityValue(model.state.callID == nil ? "" : "You · \(person.rawValue) · \(DeviceIdentity.label)")
                        .accessibilityIdentifier("enrolled-installation")
                }
            }
            .font(.system(size: type.subtitle))
            .frame(minHeight: reserveSpace ? 52 : 26, alignment: .topLeading)
        }
        .accessibilityCustomContent("Enrolled installation", Text("\(person.rawValue) · \(DeviceIdentity.label)"))
    }

    @ViewBuilder private var feedback: some View {
        if let revocation = call.revocation {
            Text(revocation)
                .accessibilityIdentifier("call-approvals-revoked")
                .padding(.top, 26)
        }
        if model.audio.stopState == .unconfirmed {
            Button("Retry microphone stop", action: model.retryMicrophoneStop)
                .buttonStyle(CallButtonStyle(kind: .primary))
                .accessibilityHint("Tries again to turn off this phone’s microphone.")
                .padding(.top, 16)
        }
        let warnings = call.warnings
        if !warnings.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(warnings) { warning in
                    Label(warning.text, systemImage: "exclamationmark.triangle")
                        .accessibilityLabel(warning.text)
                        .accessibilityIdentifier(warning.id)
                }
            }
            .font(.body)
            .foregroundStyle(CallStyle.destructive)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(CallStyle.warningFill, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 16)
        }
        if !model.active && !model.busy && model.audio.stopState == nil {
            VStack(alignment: .leading, spacing: 12) {
                MicrophoneReadiness()
            }
            .buttonStyle(CallButtonStyle(kind: .primary))
            .font(.body)
            .padding(.top, 16)
        }
    }

    private var actions: some View {
        let callID = model.state.callID
        return VStack(spacing: 12) {
            if model.active {
                if let action = call.primary {
                    Button(action.rawValue) {
                        switch action {
                        case .approve:
                            #if SC_CAPTURE
                            Diagnostics.current?.record(.tap, .approve, call: callID)
                            #endif
                            Task {
                                guard model.state.callID == callID else { return }
                                await model.approve()
                            }
                        case .join: model.joinAudio()
                        case .retry: model.retryAudio()
                        case .settings:
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityHint(call.notices.joined(separator: " "))
                    .disabled(!model.hasCurrentState || (action == .join && model.audio.stopState != nil))
                }
                Button(call.endTitle, role: .destructive) {
                    #if SC_CAPTURE
                    Diagnostics.current?.record(.tap, .end, call: callID)
                    #endif
                    Task {
                        guard model.state.callID == callID else { return }
                        await model.endCall()
                    }
                }
                .buttonStyle(CallButtonStyle(kind: call.primary == nil ? .end : .secondary))
                .accessibilityHint(model.awaitingEndConfirmation
                    ? "Asks the service to confirm the call has ended." : "Ends the call for both of you.")
            } else {
                Button("Start call with \(call.peer)") {
                    #if SC_CAPTURE
                    Diagnostics.current?.record(.tap, .start, call: callID)
                    #endif
                    Task { await model.start() }
                }
                    .buttonStyle(CallButtonStyle(kind: .primary))
                    .accessibilityHint(call.notices.first ?? "")
                    .disabled(!model.hasCurrentState)
            }
        }
        .disabled(model.busy)
    }
}
