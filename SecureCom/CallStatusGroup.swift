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
                    Text("Service approval")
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
    private var audioRow: some View {
        HStack(alignment: .top, spacing: size.isAccessibilitySize ? 8 : 18) {
            if let on = call.model.audioPhase.microphoneOn {
                CallIcon(kind: on ? .micOn : .micOff)
            } else {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 28, height: 26)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Service · \(call.room)")
                    .accessibilityIdentifier("room-access")
                Text(call.audioDescription)
                    .accessibilityIdentifier("call-audio-status")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, size.isAccessibilitySize ? 14 : 26).padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 66)
    }

    private var endedMicrophone: some View {
        Label(call.audioDescription, systemImage: call.model.audioPhase == .off ? "mic.slash" : "ellipsis.circle")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, size.isAccessibilitySize ? 14 : 26)
            .padding(.vertical, 12)
            .frame(minHeight: 62)
            .accessibilityIdentifier("call-audio-status")
    }
}
