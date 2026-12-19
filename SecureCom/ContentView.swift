import SwiftUI
import AVFAudio

private struct MicrophoneReadiness: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var permission = AVAudioApplication.shared.recordPermission
    @State private var requesting = false

    var body: some View {
        Group {
            if permission != .granted {
                Section {
                    if permission == .denied {
                        Button("Open Microphone Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    } else {
                        Button("Enable Microphone") {
                            requesting = true
                            Task {
                                #if DEBUG
                                let logging = Diagnostics.current
                                logging?.record(.readiness, .started)
                                #endif
                                _ = await AVAudioApplication.requestRecordPermission()
                                permission = AVAudioApplication.shared.recordPermission
                                #if DEBUG
                                logging?.record(.readiness, permission == .granted ? .success : .denied)
                                #endif
                                requesting = false
                            }
                        }
                        .disabled(requesting)
                        .accessibilityIdentifier("prepare-microphone")
                    }
                } footer: {
                    Text("Allow microphone access now to avoid a prompt during your first call. Your microphone stays off until you both approve.")
                }
            }
        }
        .onChange(of: phase) {
            if phase == .active { permission = AVAudioApplication.shared.recordPermission }
        }
    }
}


struct ContentView: View {
    let model: CallModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    // Keep white titles legible on filled buttons in either appearance.
    private let actionBlue = Color(red: 0.02, green: 0.32, blue: 0.70)
    private var warningRed: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.62, blue: 0.60) : Color(red: 0.66, green: 0.08, blue: 0.09)
    }

    private var rowLayout: AnyLayout {
        typeSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    }

    #if DEBUG
    @State private var showsLogs = false
    @Environment(\.verticalSizeClass) private var heightClass
    private var scrollLogStatus: Bool { heightClass == .compact || typeSize.isAccessibilitySize }
    @State private var showsFullTrace = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG
                if scrollLogStatus, let log = Diagnostics.current {
                    CaptureStatus(log: log)
                }
                #endif
                if let enrollment = model.enrollment {
                    callSections(enrollment)
                    if !model.active && !model.busy { MicrophoneReadiness() }
                } else if let issue = model.installationIssue {
                    Section("Installation unavailable") {
                        Label(issue.localizedDescription, systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("installation-issue")
                        if issue != .unsupportedDevice {
                            Button("Retry", action: model.checkInstallation)
                        }
                    }
                } else {
                    setupSection
                }

                if let message = model.message {
                    Section {
                        Label(message, systemImage: "exclamationmark.circle")
                            .foregroundStyle(warningRed)
                            .accessibilityIdentifier("call-error")
                    }
                }

                #if DEBUG
                if model.enrollment != nil {
                    RecentCallActivity(trace: model.trace) { showsFullTrace = true }
                }
                #endif
            }
            .scrollDismissesKeyboard(.interactively)
            .listSectionSpacing(12)
            .tint(colorScheme == .dark ? Color.cyan : actionBlue)
            .navigationTitle("SecureCom")
            .navigationBarTitleDisplayMode(.inline)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                #if DEBUG
                Diagnostics.current?.record(.unlock)
                #endif
                model.checkInstallation()
            }
            #if DEBUG
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Logs") { showsLogs = true }
                        .accessibilityHint("View diagnostic logs and manage phone copies.")
                        .accessibilityIdentifier("diagnostic-library")
                }
            }
            .sheet(isPresented: $showsLogs) { CaptureLibrary() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !scrollLogStatus, let log = Diagnostics.current {
                    CaptureStatus(log: log)
                        .padding(.horizontal).padding(.vertical, 10)
                        .background(.regularMaterial)
                        .overlay(alignment: .top) { Divider() }
                }
            }
            .onChange(of: model.callHeading + model.audioStatus, initial: true) {
                Diagnostics.current?.record(.render, call: model.state.callID) {
                    $0.fresh = model.hasCurrentState
                    $0.live = model.callConnected
                    $0.mic = model.currentAudio?.microphonePublished
                    $0.state(model.state, person: model.enrollment?.person)
                }
            }
            .sheet(isPresented: $showsFullTrace) {
                FullCallTrace(trace: model.trace)
            }
            #endif
        }
    }

    @ViewBuilder
    private var setupSection: some View {
        @Bindable var model = model
        Section("Set up this installation") {
            Label(DeviceIdentity.requirements, systemImage: "key.horizontal")
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.78))
                .accessibilityIdentifier("signing-requirements")
            Picker("Test user", selection: $model.person) {
                ForEach(Person.allCases) { person in
                    Text(person.rawValue).tag(person)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.busy)
            VStack(alignment: .leading, spacing: 5) {
                Text("Approval server").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                TextField("Server URL", text: $model.serverAddress)
                    .accessibilityLabel("Approval server")
                    .disabled(model.busy)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("One-time setup code").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                SecureField("Enter code", text: $model.code)
                    .accessibilityLabel("One-time setup code")
                    .disabled(model.busy)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("setup-code")
            }
            Button {
                #if DEBUG
                Diagnostics.current?.record(.tap, .register, call: model.state.callID)
                #endif
                Task { await model.register() }
            } label: {
                actionLabel("Register installation")
            }
            .buttonStyle(.borderedProminent).tint(actionBlue)
            .disabled(model.code.isEmpty || model.busy)
        }
        #if DEBUG
        Section {
            Button("Full Trace") { showsFullTrace = true }
        }
        #endif
    }

    @ViewBuilder
    private func callSections(_ enrollment: Enrollment) -> some View {
        Section {
            rowLayout {
                Text("You · \(enrollment.person.rawValue)")
                    .font(.headline)
                if typeSize < .xxLarge { Spacer(minLength: 0) }
                Text(DeviceIdentity.label)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.78))
                    .multilineTextAlignment(typeSize >= .xxLarge ? .leading : .trailing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("enrolled-installation")
        }
        if !model.hasReceivedState {
            Section("Call status") {
                if let issue = model.connectionIssue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("connection-issue")
                    Text("Call status unknown. Retrying…")
                } else {
                    ProgressView("Checking call status…")
                }
            }
        } else {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.callHeading)
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("call-heading")
                    if model.state.ended {
                        Text("Call approvals revoked")
                            .font(.subheadline)
                            .accessibilityIdentifier("call-approvals-revoked")
                    }
                    if let guidance = model.approvalGuidance {
                        Text(guidance).font(.subheadline)
                    }
                    if let issue = model.connectionIssue {
                        Label("Approval status out of date", systemImage: "exclamationmark.triangle")
                            .accessibilityHint("\(issue) Retrying automatically.")
                            .accessibilityIdentifier("connection-issue")
                    }
                }
                statusRow("Audio", value: model.audioStatus)
                    .accessibilityIdentifier("call-audio-status")
                if model.audio.stopState == .unconfirmed {
                    Button("Retry microphone stop", action: model.retryMicrophoneStop)
                }
                callActions(enrollment)
                if model.active && model.endAction == .canceled && !model.awaitingEndConfirmation {
                    Text("Cancel ends the call for both of you.")
                        .font(.footnote)
                }
            }
            if model.active || model.state.ended { callStatus(enrollment.person) }
        }
    }

    private func callStatus(_ local: Person) -> some View {
        Section {
            if !model.state.ended {
                approvalRow(local, isLocal: true)
                approvalRow(local.peer, isLocal: false)
            }
            statusRow("Room access", value: model.roomAccessStatus)
                .accessibilityIdentifier("room-access")
            if model.closureUnconfirmed {
                Label("Audio room closure unconfirmed", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("room-closure-warning")
            }
            if model.state.participantRemovalPending == true {
                Label("Audio participant removal unconfirmed", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("participant-removal-warning")
            }
            #if DEBUG && targetEnvironment(simulator)
            LabeledContent(
                "Audio packets received",
                value: model.audioAttempt == nil ? "—" : (model.currentAudio?.receivedPackets ?? 0).formatted()
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Audio packets received")
            .accessibilityValue(model.audioAttempt == nil ? "—" : String(model.currentAudio?.receivedPackets ?? 0))
            .accessibilityIdentifier("incoming-packets")
            #endif
        }
    }

    private func statusRow(_ title: String, value: String) -> some View {
        rowLayout {
            Text(title)
            if typeSize < .xxLarge { Spacer(minLength: 0) }
            Text(value)
                .multilineTextAlignment(typeSize >= .xxLarge ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func approvalRow(_ person: Person, isLocal: Bool) -> some View {
        let result = model.state.results[person.rawValue]
        let required = result?.mlDsa.title ?? "Unknown"
        let optional = result?.ecdsa.title ?? "Unknown"
        let label = isLocal ? "You" : person.rawValue
        return rowLayout {
            Text(label).font(.headline)
            if typeSize < .xxLarge { Spacer(minLength: 0) }
            VStack(alignment: typeSize >= .xxLarge ? .leading : .trailing, spacing: 4) {
                Text("ML-DSA-65 · \(required) (required)")
                Text("ECDSA · \(optional) (optional)").font(.subheadline)
            }
            .multilineTextAlignment(typeSize >= .xxLarge ? .leading : .trailing)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("Required ML-DSA-65 · \(required). Optional ECDSA · \(optional).")
        .accessibilityIdentifier("approval-\(person.rawValue)")
    }

    @ViewBuilder
    private func callActions(_ enrollment: Enrollment) -> some View {
        if model.active {
            let actions = typeSize >= .xxLarge || model.awaitingEndConfirmation
                ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
            actions {
                if model.awaitingEndConfirmation {
                    Text(model.audio.stopState == nil ? "Microphone off" : "Ending…")
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if !model.localApprovalVerified {
                    Button {
                        #if DEBUG
                        Diagnostics.current?.record(.tap, .approve, call: model.state.callID)
                        #endif
                        Task { await model.approve() }
                    } label: {
                        actionLabel("Approve")
                    }
                    .buttonStyle(.borderedProminent).tint(actionBlue)
                    .disabled(!model.hasCurrentState)
                } else if model.needsAudioJoin {
                    Button(action: model.joinAudio) {
                        actionLabel("Join Audio")
                    }
                    .buttonStyle(.borderedProminent).tint(actionBlue)
                    .disabled(!model.hasCurrentState || model.audio.stopState != nil)
                } else if model.audio.stopState == nil && model.currentAudio?.canRetry == true {
                    Button(action: model.retryAudio) {
                        actionLabel("Retry Audio")
                    }
                    .buttonStyle(.borderedProminent).tint(actionBlue)
                    .disabled(!model.hasCurrentState)
                } else if model.state.roomAccess {
                    Text(model.audioActionStatus)
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                Button(role: .destructive) {
                    #if DEBUG
                    Diagnostics.current?.record(.tap, .end, call: model.state.callID)
                    #endif
                    Task { await model.endCall() }
                } label: {
                    actionLabel(model.awaitingEndConfirmation ? "Retry \(model.endAction.actionTitle)" : model.endAction.actionTitle)
                }
                .buttonStyle(.bordered).tint(warningRed)
            }
            .disabled(model.busy)
        } else {
            Button {
                #if DEBUG
                Diagnostics.current?.record(.tap, .start, call: model.state.callID)
                #endif
                Task { await model.start() }
            } label: {
                actionLabel("Start call with \(enrollment.person.peer.rawValue)")
            }
            .buttonStyle(.borderedProminent).tint(actionBlue)
            .disabled(model.busy || !model.hasCurrentState)
            #if DEBUG
            .accessibilityIdentifier("start-call")
            #endif
        }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 34)
    }
}
