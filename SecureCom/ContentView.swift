import SwiftUI

struct ContentView: View {
    let model: CallModel
    #if DEBUG
    @State private var showsFullTrace = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                if let enrollment = model.enrollment {
                    callSections(enrollment)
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
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("call-error")
                    }
                }
            }
            .listSectionSpacing(12)
            .navigationTitle("SecureCom")
            .navigationBarTitleDisplayMode(.inline)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                model.checkInstallation()
            }
            #if DEBUG
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.enrollment != nil {
                    RecentCallActivity(trace: model.trace) { showsFullTrace = true }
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
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("signing-requirements")
            Picker("Test user", selection: $model.person) {
                ForEach(Person.allCases) { person in
                    Text(person.rawValue).tag(person)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.busy)
            VStack(alignment: .leading, spacing: 5) {
                Text("Approval server").font(.subheadline.weight(.medium))
                TextField("Server URL", text: $model.serverAddress)
                    .accessibilityLabel("Approval server")
                    .disabled(model.busy)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("One-time setup code").font(.subheadline.weight(.medium))
                SecureField("Enter code", text: $model.code)
                    .accessibilityLabel("One-time setup code")
                    .disabled(model.busy)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("setup-code")
            }
            Button {
                Task { await model.register() }
            } label: {
                actionLabel("Register installation")
            }
            .buttonStyle(.borderedProminent)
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
            HStack(alignment: .firstTextBaseline) {
                Text("You · \(enrollment.person.rawValue)")
                    .font(.headline)
                Spacer()
                Text(DeviceIdentity.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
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
                    if let guidance = model.approvalGuidance {
                        Text(guidance).font(.subheadline)
                    }
                    if let issue = model.connectionIssue {
                        Label("Approval status out of date", systemImage: "exclamationmark.triangle")
                            .accessibilityHint("\(issue) Retrying automatically.")
                            .accessibilityIdentifier("connection-issue")
                    }
                }
            LabeledContent("Audio", value: model.audioStatus)
                .accessibilityElement(children: .combine)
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
            if model.state.ended {
                Label("Call approvals revoked", systemImage: "lock.fill")
                    .accessibilityIdentifier("call-approvals-revoked")
            } else {
                approvalRow(local, isLocal: true)
                approvalRow(local.peer, isLocal: false)
            }
            LabeledContent("Room access", value: model.roomAccessStatus)
                .accessibilityElement(children: .combine)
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

    private func approvalRow(_ person: Person, isLocal: Bool) -> some View {
        LabeledContent(isLocal ? "You" : person.rawValue) {
            if let result = model.state.results[person.rawValue] {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("ML-DSA-65 · \(result.mlDsa.title) (required)")
                    Text("ECDSA (optional) · \(result.ecdsa.title)")
                        .font(.caption)
                }
                .multilineTextAlignment(.trailing)
            } else {
                Text("Unknown")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("approval-\(person.rawValue)")
    }

    @ViewBuilder
    private func callActions(_ enrollment: Enrollment) -> some View {
        if model.active {
            HStack(spacing: 12) {
                if model.awaitingEndConfirmation {
                    Text(model.audio.stopState == nil ? "Microphone off" : "Ending…")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if !model.localApprovalVerified {
                    Button {
                        Task { await model.approve() }
                    } label: {
                        actionLabel("Approve")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasCurrentState)
                } else if model.needsAudioJoin {
                    Button(action: model.joinAudio) {
                        actionLabel("Join Audio")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasCurrentState || model.audio.stopState != nil)
                } else if model.audio.stopState == nil && model.currentAudio?.canRetry == true {
                    Button(action: model.retryAudio) {
                        actionLabel("Retry Audio")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.hasCurrentState)
                } else if model.state.roomAccess {
                    Text(model.audioActionStatus)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                Button(role: .destructive) {
                    Task { await model.endCall() }
                } label: {
                    actionLabel(model.awaitingEndConfirmation ? "Retry \(model.endAction.actionTitle)" : model.endAction.actionTitle)
                }
                .buttonStyle(.bordered)
            }
            .disabled(model.busy)
        } else {
            Button {
                Task { await model.start() }
            } label: {
                actionLabel("Start call with \(enrollment.person.peer.rawValue)")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy || !model.hasCurrentState)
        }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 34)
    }
}
