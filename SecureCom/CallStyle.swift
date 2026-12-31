import SwiftUI

enum CallStyle {
    private static func color(_ light: Int, dark: Int? = nil, high: Int? = nil, highDark: Int? = nil) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let standard = isDark ? dark ?? light : light
            let increased = isDark ? highDark ?? dark ?? high : high
            let rgb = traits.accessibilityContrast == .high ? increased ?? standard : standard
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let canvas = color(0xF6F7FC, dark: 0x000000)
    static let group = color(0xFFFFFF, dark: 0x1C1C1E)
    static let ink = color(0x101114, dark: 0xFFFFFF)
    static let pending = color(0x525D76, dark: 0xC2CBDE, high: 0x28324B, highDark: 0xF1F5FF)
    static let divider = color(0xDEE3ED, dark: 0x48484A, high: 0x777E8D, highDark: 0x969699)
    static let verifiedFill = color(0xE6FBE8, dark: 0x143D22)
    static let verifiedText = color(0x086612, dark: 0xACF4BA)
    static let check = color(0x087E1E)
    static let micOn = color(0x0064E8, dark: 0x70B8FF)
    static let micOff = color(0x666A73, dark: 0xC1C2CB)
    static let primary = color(0x005EDC, high: 0x003FAD)
    static let warningFill = color(0xFFF0F1, dark: 0x38151A)
    static let destructive = color(0xAC0010, dark: 0xFFADAF, high: 0x80000C, highDark: 0xFFE3E5)
    static let destructiveFill = color(0xFAD5D8, dark: 0x571A23)
    static let disabled = color(0xD9DDE6, dark: 0x353740)
    static let disabledText = color(0x535D73, dark: 0xC8CCDC)

    struct Insets {
        let compact: Bool
        var body: CGFloat { compact ? 24 : 36 }
        var group: CGFloat { compact ? 12 : 18 }
        var action: CGFloat { compact ? 20 : 28 }
    }
}

struct CallType: DynamicProperty {
    @ScaledMetric(relativeTo: .largeTitle) var title: CGFloat = 40
    @ScaledMetric(relativeTo: .title3) var subtitle: CGFloat = 21
    @ScaledMetric(relativeTo: .body) var row: CGFloat = 20
    @ScaledMetric(relativeTo: .body) var status: CGFloat = 19
    @ScaledMetric(relativeTo: .title2) var action: CGFloat = 24
}

struct CallButtonStyle: ButtonStyle {
    enum Kind { case primary, end, secondary }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled
    private var type = CallType()

    init(kind: Kind) {
        self.kind = kind
    }

    private var background: Color {
        if kind == .secondary { return .clear }
        guard enabled else { return CallStyle.disabled }
        return kind == .primary ? CallStyle.primary : CallStyle.destructiveFill
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: type.action, weight: .semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: kind == .secondary ? 48 : 62)
            .foregroundStyle(enabled ? (kind == .primary ? Color.white : CallStyle.destructive) : CallStyle.disabledText)
            .background(background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct VerifiedBadge: View {
    let live: Bool
    @Environment(\.dynamicTypeSize) private var size
    private var type = CallType()

    init(live: Bool = false) {
        self.live = live
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(.white)
                .strokeBorder(CallStyle.check, lineWidth: 1.75)
                .frame(width: 22, height: 22)
                .overlay {
                    Path { path in
                        path.move(to: CGPoint(x: 5.5, y: 11))
                        path.addLine(to: CGPoint(x: 9, y: 14.5))
                        path.addLine(to: CGPoint(x: 16.5, y: 7))
                    }
                    .stroke(CallStyle.check, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                }
                .accessibilityHidden(true)
            Text("Verified")
                .font(.system(size: type.status, weight: .medium))
                .foregroundStyle(CallStyle.verifiedText)
                .frame(minHeight: 24)
        }
        .padding(.horizontal, live || size.isAccessibilitySize ? 8 : 14)
        .padding(.vertical, 6)
        .background(CallStyle.verifiedFill, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct CallIcon: View {
    enum Kind { case phone, micOn, micOff }
    let kind: Kind

    var body: some View {
        Image(systemName: kind == .phone ? "iphone" : kind == .micOn ? "mic" : "mic.slash")
            .resizable()
            .symbolRenderingMode(.monochrome)
            .scaledToFit()
            .foregroundStyle(kind == .phone ? CallStyle.ink : kind == .micOn ? CallStyle.micOn : CallStyle.micOff)
            .frame(width: kind == .phone ? 17 : 23, height: 26)
            .frame(width: 28)
            .accessibilityHidden(true)
    }
}

struct CallDivider: View {
    @Environment(\.displayScale) private var scale
    let leading: CGFloat
    var trailing: CGFloat = 24

    var body: some View {
        Rectangle().fill(CallStyle.divider).frame(height: 1 / scale)
            .padding(.leading, leading).padding(.trailing, trailing)
            .accessibilityHidden(true)
    }
}

/// Keep the owner and result together when one line won't fit.
struct CallRow<Label: View, Value: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    let gap: CGFloat
    @ViewBuilder let label: Label
    @ViewBuilder let value: Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if size < .xxLarge {
                HStack(spacing: 0) {
                    label.fixedSize()
                    Spacer(minLength: gap)
                    value.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                label
                value
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview("Approval marks") {
    VStack(spacing: 24) {
        VerifiedBadge()
        VerifiedBadge(live: true)
        Button("Approve") {}.buttonStyle(CallButtonStyle(kind: .primary))
        Button("Hang Up") {}.buttonStyle(CallButtonStyle(kind: .end))
    }.padding(28)
}
