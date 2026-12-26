import SwiftUI
import AVFAudio

struct MicrophoneReadiness: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var permission = AVAudioApplication.shared.recordPermission
    @State private var requesting = false

    var body: some View {
        Group {
            if permission != .granted {
                Section {
                    if permission == .denied {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .frame(minHeight: 44)
                        .accessibilityHint(CallPresentation.settingsHelp)
                    } else {
                        Button("Allow Microphone Access") {
                            requesting = true
                            Task {
                                #if DEBUG || SC_CAPTURE
                                let logging = Diagnostics.current
                                logging?.record(.readiness, .started)
                                #endif
                                _ = await AVAudioApplication.requestRecordPermission()
                                permission = AVAudioApplication.shared.recordPermission
                                #if DEBUG || SC_CAPTURE
                                logging?.record(.readiness, permission == .granted ? .success : .denied)
                                #endif
                                requesting = false
                            }
                        }
                        .frame(minHeight: 44)
                        .accessibilityHint("Asks for permission. Audio stays off.")
                        .disabled(requesting)
                        .accessibilityIdentifier("prepare-microphone")
                    }
                } footer: {
                    if permission == .denied {
                        Text("Microphone access is off. \(CallPresentation.settingsHelp)")
                    } else {
                        Text("You can also allow access during your first call. Granting permission doesn’t start audio.")
                            .foregroundStyle(Color(uiColor: .label))
                    }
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

    #if DEBUG || SC_DEVELOPER_UI
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
    @State private var showsLogs = false
    @Environment(\.verticalSizeClass) private var heightClass
    private var scrollLogStatus: Bool { heightClass == .compact || typeSize.isAccessibilitySize }
    @State private var showsFullTrace = false
    #endif

    var body: some View {
        Group {
            #if DEBUG || SC_DEVELOPER_UI
            installationForm
            #else
            if let enrollment = model.enrollment {
                ReleaseCallView(model: model, person: enrollment.person)
            } else {
                installationForm
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            #if DEBUG || SC_CAPTURE
            Diagnostics.current?.record(.unlock)
            #endif
            model.checkInstallation()
        }
    }

    private var installationForm: some View {
        NavigationStack {
            Form {
                #if DEBUG || SC_DEVELOPER_UI
                if scrollLogStatus, let log = Diagnostics.current {
                    CaptureStatus(log: log)
                }
                if let enrollment = model.enrollment {
                    callSections(enrollment)
                    if !model.active && !model.busy { MicrophoneReadiness() }
                }
                #endif
                if let issue = model.installationIssue, model.enrollment == nil {
                    Section("Installation unavailable") {
                        Label(issue.localizedDescription, systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("installation-issue")
                        if issue != .unsupportedDevice {
                            Button("Retry", action: model.checkInstallation)
                                .accessibilityHint("Checks this phone’s existing installation again.")
                        }
                    }
                } else if model.enrollment == nil {
                    setupSection
                }

                if model.enrollment != nil, let message = model.message {
                    Section { errorLabel(message) }
                }

                #if DEBUG || SC_DEVELOPER_UI
                if model.enrollment != nil {
                    RecentCallActivity(trace: model.trace) { showsFullTrace = true }
                }
                #endif
            }
            .onChange(of: model.message) { _, message in
                if let message { AccessibilityNotification.Announcement(message).post() }
            }
            .scrollDismissesKeyboard(.interactively)
            .listSectionSpacing(12)
            .tint(colorScheme == .dark ? Color.cyan : actionBlue)
            #if DEBUG && !targetEnvironment(simulator)
            .navigationTitle("SecureCom · Developer")
            #else
            .navigationTitle("SecureCom")
            #endif
            .navigationBarTitleDisplayMode(.inline)
            #if DEBUG || SC_DEVELOPER_UI
            .onChange(of: phase) {
                if phase == .active { microphoneDenied = AVAudioApplication.shared.recordPermission == .denied }
            }
            .onChange(of: model.currentAudio?.canRetry) {
                microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
            }
            .toolbar {
                if let log = Diagnostics.current, log.canStop {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { log.stop() } label: {
                            let label = Label(log.closing ? "Cancel transfer" : "Stop logging", systemImage: "stop.circle.fill")
                            if typeSize >= .xxLarge { label.labelStyle(.iconOnly) }
                            else { label.labelStyle(.titleAndIcon) }
                        }
                        .tint(warningRed)
                        .accessibilityHint("Stops this phone’s log and cancels any pending transfer. Your call continues.")
                        .accessibilityIdentifier("capture-stop-now")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Logs") { showsLogs = true }
                        .buttonStyle(.borderedProminent)
                        .tint(actionBlue)
                        .foregroundStyle(.white)
                        .accessibilityHint("View diagnostic logs and manage phone copies.")
                        .accessibilityIdentifier("diagnostic-library")
                }
            }
            .sheet(isPresented: $showsLogs) { CaptureLibrary(enrolledServer: model.enrollment?.server) }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !scrollLogStatus, let log = Diagnostics.current {
                    CaptureStatus(log: log)
                        .padding(.horizontal).padding(.vertical, 10)
                        .background(.regularMaterial)
                        .overlay(alignment: .top) { Divider() }
                }
            }
            .onChange(of: model.callHeading + model.audioStatus, initial: true) {
                model.recordAudioRender()
            }
            .sheet(isPresented: $showsFullTrace) {
                FullCallTrace(trace: model.trace)
            }
            #endif
        }
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(warningRed)
            .accessibilityIdentifier("call-error")
    }

    @ViewBuilder
    private var setupSection: some View {
        @Bindable var model = model
        let missingServer = model.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let participant = Picker("Who is using this phone?", selection: $model.person) {
            ForEach(Person.allCases) { person in
                Text(person.rawValue).tag(person)
            }
        }.disabled(model.busy)
        Section("Set up SecureCom") {
            Label(DeviceIdentity.requirements, systemImage: "key.horizontal")
                .font(.subheadline)
                .foregroundStyle(.primary.opacity(0.78))
                .accessibilityIdentifier("signing-requirements")
            if typeSize >= .xxLarge {
                participant.pickerStyle(.inline)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Who is using this phone?").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                    participant.pickerStyle(.segmented).frame(minHeight: 44)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Approval server").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                #if targetEnvironment(simulator)
                TextField("Server URL", text: $model.serverAddress)
                    .accessibilityLabel("Approval server")
                    .frame(minHeight: 44)
                    .disabled(model.busy)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                #else
                if let server = DeploymentPolicy.phone?.approval {
                    Text(server)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Approval server, configured by this build")
                        .accessibilityValue(server)
                    Text("Fixed for this build. Check the address with the test operator before entering your code.")
                        .font(.footnote)
                } else {
                    Label("Server settings missing. Ask the test operator for a build with approval and audio servers configured.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(warningRed)
                        .accessibilityIdentifier("deployment-missing")
                }
                #endif
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("One-time setup code").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                SecureField("Enter code", text: $model.code)
                    .privacySensitive()
                    .frame(minHeight: 44)
                    .accessibilityLabel("One-time setup code")
                    .accessibilityHint("Enter the code for \(model.person.rawValue).")
                    .disabled(model.busy || missingServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .accessibilityIdentifier("setup-code")
                Text("Use the code your server administrator provided for \(model.person.rawValue).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let message = model.message { errorLabel(message) }
            Button {
                #if DEBUG || SC_CAPTURE
                Diagnostics.current?.record(.tap, .register, call: model.state.callID)
                #endif
                Task { await model.register() }
            } label: {
                actionLabel(model.busy ? "Setting up…" : "Complete Setup")
            }
            .buttonStyle(.borderedProminent).tint(actionBlue)
            .accessibilityHint("Enrolls this phone as \(model.person.rawValue).")
            .disabled(model.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || missingServer || model.busy)
        }
        #if DEBUG || SC_DEVELOPER_UI
        Section {
            Button("Full Trace") { showsFullTrace = true }
        }
        #endif
    }

    #if DEBUG || SC_DEVELOPER_UI
    @ViewBuilder
    private func callSections(_ enrollment: Enrollment) -> some View {
        let call = CallPresentation(model: model, person: enrollment.person, microphoneDenied: microphoneDenied)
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
                    if let revocation = call.revocation {
                        Text(revocation)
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
                if let notice = call.resumeNotice { Text(notice) }
                if call.primary != nil {
                    ForEach(call.notices, id: \.self) { Text($0).font(.subheadline) }
                }
                callActions(enrollment, call: call)
                if model.active && call.endTitle == CallEndReason.canceled.actionTitle {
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
            #if targetEnvironment(simulator)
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
    private func callActions(_ enrollment: Enrollment, call: CallPresentation) -> some View {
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
                        Diagnostics.current?.record(.tap, .approve, call: model.state.callID)
                        Task { await model.approve() }
                    } label: {
                        actionLabel("Approve")
                    }
                    .buttonStyle(.borderedProminent).tint(actionBlue)
                    .disabled(!model.hasCurrentState)
                } else if call.primary == .settings {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        actionLabel("Open Settings")
                    }
                    .buttonStyle(.borderedProminent).tint(actionBlue)
                    .disabled(!model.hasCurrentState || model.audio.stopState != nil)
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
                    Diagnostics.current?.record(.tap, .end, call: model.state.callID)
                    Task { await model.endCall() }
                } label: {
                    actionLabel(call.endTitle)
                }
                .buttonStyle(.bordered).tint(warningRed)
            }
            .disabled(model.busy)
        } else {
            Button {
                Diagnostics.current?.record(.tap, .start, call: model.state.callID)
                Task { await model.start() }
            } label: {
                actionLabel("Start call with \(enrollment.person.peer.rawValue)")
            }
            .buttonStyle(.borderedProminent).tint(actionBlue)
            .disabled(model.busy || !model.hasCurrentState)
            .accessibilityIdentifier("start-call")
        }
    }

    #endif

    private func actionLabel(_ title: String) -> some View {
        Text(title)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 34)
    }
}
