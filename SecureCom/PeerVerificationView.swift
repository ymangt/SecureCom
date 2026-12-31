import SwiftUI

/// Presented only while idle. The application supplies a freshly authenticated
/// directory fetch and a local-only comparison model shared by both layouts.
struct PeerVerificationView: View {
    let model: PeerVerification
    let close: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var request: Task<Void, Never>?
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Group {
                    if scenePhase == .active {
                        content
                    } else {
                        Text("Verification paused")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                Button {
                    request?.cancel()
                    if model.phase != .verified { model.cancel() }
                    close()
                } label: {
                    Text(model.phase == .verified ? "Done" : "Cancel")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(CallStyle.micOn)
                .background(CallStyle.group)
                .accessibilityIdentifier("pair-close")
            }
            .background(CallStyle.canvas.ignoresSafeArea())
            .foregroundStyle(CallStyle.ink)
            .navigationTitle("Verify peer")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: scenePhase, initial: true) { old, next in
            if next == .active {
                if model.phase == .loading { reload() }
            } else if old == .active {
                request?.cancel()
                model.cancel()
            }
        }
        .onDisappear {
            request?.cancel()
            if model.phase != .verified { model.cancel() }
        }
    }

    private var content: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.warning {
                        Text("Numbers changed or verification was interrupted. Calls are blocked. Compare every group again before trusting this device.")
                            .font(.headline)
                            .foregroundStyle(CallStyle.destructive)
                            .padding()
                            .background(CallStyle.destructiveFill, in: RoundedRectangle(cornerRadius: 16))
                            .accessibilityIdentifier("pair-warning")
                    }
                    switch model.phase {
                    case .loading:
                        ProgressView("Checking devices…")
                    case .comparing:
                        comparison
                    case .verified:
                        Label("Peer verified on this device", systemImage: "checkmark.shield.fill")
                            .font(.title2.bold())
                            .foregroundStyle(CallStyle.verifiedText)
                            .accessibilityIdentifier("pair-verified")
                        Text("The other person must also verify the numbers on their device.")
                    default:
                        Text(reason).font(.headline)
                        Button("Check again", action: reload)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .accessibilityIdentifier("pair-retry")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(20)
                .id("start")
            }
            .onChange(of: model.phase) {
                scroll.scrollTo("start", anchor: .top)
                focused = true
            }
        }
    }

    @ViewBuilder private var comparison: some View {
        if let person = model.person {
            VStack(alignment: .leading, spacing: 8) {
                Text("John and Mark").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($focused)
                Text("You are \(person.rawValue) · \(model.profile.label)")
                    .font(.subheadline.bold()).foregroundStyle(CallStyle.pending)
            }
            Text("Compare all 16 groups with \(person.peer.rawValue) in person or over a channel you already trust. Both of you must check each group on your own device.")
            Text("VoiceOver reads a group when you focus it. Anyone nearby can hear it. Use headphones for privacy.")
                .font(.callout).foregroundStyle(CallStyle.pending)
        }
        VStack(spacing: 0) {
            ForEach(Array(model.groups.enumerated()), id: \.offset) { index, value in
                if index > 0 { Divider().padding(.leading, 16) }
                group(index, value)
            }
        }
        .background(CallStyle.group, in: RoundedRectangle(cornerRadius: 18))
        .privacySensitive()
        .textSelection(.disabled)

        Text("\(model.checked.count) of 16 checked").font(.headline.monospacedDigit())
        Button("Different numbers", role: .destructive) { model.different() }
            .accessibilityIdentifier("pair-different")
            .frame(maxWidth: .infinity, minHeight: 48)
            .buttonStyle(.bordered).controlSize(.large)
        Button("All groups match") {
            request = Task { await model.confirm() }
        }
        .accessibilityIdentifier("pair-confirm")
        .frame(maxWidth: .infinity, minHeight: 48)
        .buttonStyle(.bordered).controlSize(.large)
        .disabled(!model.canConfirm)
    }

    private func group(_ index: Int, _ value: String) -> some View {
        let selected = model.checked.contains(index)
        let spoken = value.map(String.init).joined(separator: " ")
        return Button {
            model.toggle(index)
        } label: {
            HStack {
                Text("\(index + 1)").font(.body.monospacedDigit()).foregroundStyle(CallStyle.pending)
                Spacer()
                Text(verbatim: value).font(.title2.monospaced().bold()).fixedSize()
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? CallStyle.verifiedText : CallStyle.pending)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pair-group-\(index + 1)")
        .accessibilityLabel("Group \(index + 1) of 16, \(spoken)")
        .accessibilityHint(selected ? "Uncheck this group" : "Check only if this group matches")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func reload() {
        request?.cancel()
        request = Task { await model.start() }
    }

    private var reason: String {
        switch model.phase {
        case .waiting: "Waiting for the other device to finish setup."
        case .busy: "Finish the current call or pending hangup before comparing."
        case .locked: "Unlock this device and try again."
        case .missingKey: "The saved signing key is missing or invalid. Restore the original enrollment before continuing."
        case .invalidEnrollment: "Check the original enrollment on this device."
        case .mismatch: "Check both devices and their service settings together."
        case .incompatible: "The service doesn’t support this version of verification."
        case .canceled: "Comparison canceled. Start again when you’re ready."
        default: "Couldn’t check the devices. Check your connection and try again."
        }
    }
}
