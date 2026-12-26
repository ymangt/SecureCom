import SwiftUI

struct CallStatusGroup: View {
    let call: CallPresentation
    @Environment(\.dynamicTypeSize) private var size
    private var type = CallType()

    init(call: CallPresentation) {
        self.call = call
    }

    var body: some View {
        VStack(spacing: 0) {
            if call.model.active {
                device(call.approval(call.person.peer), label: "\(call.peer)’s phone", height: 66)
                    .overlay(alignment: .bottom) { CallDivider(leading: 72) }
                device(call.approval(call.person), label: "Your phone", height: 62)
                    .overlay(alignment: .bottom) { CallDivider(leading: 20) }
                audioRow
            } else {
                CallRow(gap: 8) {
                    Text("Room")
                } value: {
                    Text(call.room)
                }
                .padding(.leading, 30).padding(.trailing, 24)
                .padding(.vertical, 12)
                .frame(minHeight: 66)
                .overlay(alignment: .bottom) { CallDivider(leading: 30) }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("room-access")
                endedMicrophone
            }
        }
        .font(.system(size: type.row))
        .background(CallStyle.group, in: RoundedRectangle(cornerRadius: 22))
    }

    private func device(_ approval: CallPresentation.Approval, label: String, height: CGFloat) -> some View {
        CallRow(gap: 8) {
            HStack(alignment: .top, spacing: size.isAccessibilitySize ? 8 : 18) {
                CallIcon(kind: .phone)
                Text(label)
            }
        } value: {
            if approval.verified {
                VerifiedBadge()
            } else {
                Text(approval.status)
                    .font(.system(size: type.status))
                    .foregroundStyle(CallStyle.pending)
                    .padding(.trailing, 14)
            }
        }
        .padding(.leading, size.isAccessibilitySize ? 14 : 26).padding(.trailing, 10)
        .padding(.vertical, 10)
        .frame(minHeight: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(approval.evidence)
        .accessibilityIdentifier("approval-\(approval.owner.rawValue)")
    }

    @ViewBuilder private var microphoneIcon: some View {
        switch call.microphone {
        case .off: CallIcon(kind: .micOff)
        case .published: CallIcon(kind: .micOn)
        case .pending, .stopping: EmptyView()
        }
    }

    private var audioRow: some View {
        HStack(alignment: .top, spacing: size.isAccessibilitySize ? 8 : 18) {
            microphoneIcon
            VStack(alignment: .leading, spacing: 6) {
                switch call.microphone {
                case .published where call.model.hasCurrentState && !call.inconsistentGrant:
                    Text("\(call.peer) may already hear you.")
                case .off where call.resumeNotice != nil:
                    Text("Room access granted")
                case .off where call.model.audioAuthorizationIssue != nil || call.inconsistentGrant:
                    Text("Audio unavailable · Mic off")
                case .off where call.model.hasCurrentState && !call.model.awaitingEndConfirmation:
                    if call.primary == .settings {
                        Text("Room · \(call.room)")
                        Text(call.audioDescription)
                    } else {
                        Text(call.model.state.roomAccess ? "Room granted · Mic off" : "Room locked · Mic off")
                    }
                default:
                    if !call.grantInSubtitle {
                        Text("Room · \(call.room)")
                    }
                    Text(call.audioDescription)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, size.isAccessibilitySize ? 14 : 26).padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 66)
        .accessibilityRepresentation {
            Text("Room access · \(call.room)").accessibilityIdentifier("room-access")
            Text(call.audioDescription)
                .accessibilityIdentifier("call-audio-status")
        }
    }

    private var endedMicrophone: some View {
        Group {
            if case .stopping(let stop) = call.microphone {
                Text(stop.rawValue)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(stop == .unconfirmed ? CallStyle.destructive : CallStyle.ink)
            } else {
                CallRow(gap: 8) {
                    HStack(alignment: .top, spacing: size.isAccessibilitySize ? 8 : 18) {
                        microphoneIcon
                        Text("Microphone")
                    }
                } value: {
                    Text(call.microphone.status)
                }
            }
        }
        .padding(.leading, size.isAccessibilitySize ? 14 : 26).padding(.trailing, 24)
        .padding(.vertical, 12)
        .frame(minHeight: 62)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(call.microphone == .off ? "Microphone off" : call.microphone.status)
        .accessibilityValue(call.microphone == .off ? call.model.audioStatus : "")
        .accessibilityIdentifier("call-audio-status")
    }
}

struct LiveApprovals: View {
    let call: CallPresentation
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    private var type = CallType()

    init(call: CallPresentation, expanded: Bool, toggle: @escaping () -> Void) {
        self.call = call
        self.expanded = expanded
        self.toggle = toggle
    }

    var body: some View {
        VStack(spacing: 0) {
            Button(action: toggle) {
                summary
                    .font(.system(size: type.status))
                    .padding(.leading, 20).padding(.trailing, 13)
                    .padding(.vertical, 12)
                    .frame(minHeight: 72)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Both approvals verified. Room access · Granted")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide verification details" : "Show verification details")
            .accessibilityIdentifier("room-access")
            .accessibilityCustomContent(Text("\(call.peer)’s phone"), Text(call.approval(call.person.peer).evidence))
            .accessibilityCustomContent("Your phone", Text(call.approval(call.person).evidence))

            if expanded {
                details
            }
        }
        .background(CallStyle.group, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private var summary: some View {
        let chevron = Image(systemName: expanded ? "chevron.up" : "chevron.down")
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 18)
        if size.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    CallIcon(kind: .phone)
                    Spacer()
                    chevron
                }
                Text("Both approvals")
                VerifiedBadge(live: true)
            }
        } else {
            HStack(spacing: 6) {
                CallIcon(kind: .phone).padding(.trailing, 10)
                CallRow(gap: 6) {
                    Text("Both approvals")
                } value: {
                    VerifiedBadge(live: true)
                }
                chevron
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            detail("Both phones passed", height: 44)
                .accessibilityLabel("Both phones passed the required approval check")
            detail("ML-DSA-65 · Required", height: 48)
            detail("P-256 ECDSA · Optional", height: 56)
            ForEach([call.person.peer, call.person]) { owner in
                let approval = call.approval(owner)
                if approval.result?.ecdsa != .verified {
                    detail("\(owner.rawValue) · Optional ECDSA · \(approval.result?.ecdsa.title ?? "Unknown")", height: 48)
                        .accessibilityIdentifier("approval-\(owner.rawValue)")
                }
            }
        }
        .font(.system(size: type.row))
        .padding(.horizontal, 30)
    }

    private func detail(_ text: String, height: CGFloat) -> some View {
        Text(text)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
            .overlay(alignment: .top) { CallDivider(leading: 0, trailing: 0) }
    }
}
