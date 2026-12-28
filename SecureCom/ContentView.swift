import SwiftUI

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
            .onChange(of: model.stage, initial: true) {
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
        let call = CallPresentation(model: model, person: enrollment.person)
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
        if !model.hasReceivedState && !model.active {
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
                    Text(call.heading)
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("call-heading")
                    if let revocation = call.revocation {
                        Text(revocation)
                            .font(.subheadline)
                            .accessibilityIdentifier("call-approvals-revoked")
                    }
                    if let expiry = call.approvalExpiry {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(call.approvalCountdown(until: expiry))
                                .monospacedDigit()
                                .accessibilityIdentifier("approval-countdown")
                        }
                    } else { Text(call.subtitle).font(.subheadline) }
                    if model.pairingWarning {
                        Label("Installation changed. Compare both phones again.", systemImage: "exclamationmark.triangle")
                            .accessibilityIdentifier("pair-warning")
                    }
                    if let issue = model.connectionIssue {
                        Label("Approval status out of date", systemImage: "exclamationmark.triangle")
                            .accessibilityHint("\(issue) Retrying automatically.")
                            .accessibilityIdentifier("connection-issue")
                    }
                }
                statusRow("Audio", value: call.audioDescription)
                    .accessibilityIdentifier("call-audio-status")
                CallControls(call: call)
                if model.active || model.state.ended {
                    statusRow("Service approval", value: call.room)
                        .accessibilityIdentifier("room-access")
                }
                ForEach(call.notices, id: \.self) { Text($0).font(.subheadline) }
                if model.active && call.endTitle == CallEndReason.canceled.actionTitle {
                    Text("Cancel ends the call for both of you.")
                        .font(.footnote)
                }
            }
            if model.active || model.closureUnconfirmed { callStatus(call) }
        }
    }

    private func callStatus(_ call: CallPresentation) -> some View {
        Section {
            if model.active {
                approvalRow(call.approval(call.person), isLocal: true)
                approvalRow(call.approval(call.person.peer), isLocal: false)
            }
            if model.state.roomClosurePending == true {
                Label("Audio room closure unconfirmed", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("room-closure-warning")
            }
            if model.state.participantRemovalPending == true {
                Label("Audio participant removal unconfirmed", systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("participant-removal-warning")
            }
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

    private func approvalRow(_ approval: CallPresentation.Approval, isLocal: Bool) -> some View {
        let required = approval.status
        let optional = approval.optionalStatus
        let label = isLocal ? "You" : approval.owner.rawValue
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
        .accessibilityValue(approval.evidence)
        .accessibilityIdentifier("approval-\(approval.owner.rawValue)")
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
