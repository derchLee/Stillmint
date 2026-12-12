import SwiftUI

enum CKColor {
    private static func color(_ rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) })
    }
    static let canvas = adaptive(light: 0xF4F7F6, dark: 0x101A18)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x1B2925)
    static let ink = adaptive(light: 0x142B25, dark: 0xEDF7F1)
    static let secondary = adaptive(light: 0x52675F, dark: 0xB2C7BD)
    static let focus = adaptive(light: 0x11664D, dark: 0x7DE1B7)
    static let onFocus = adaptive(light: 0xFFFFFF, dark: 0x142B25)
    static let danger = adaptive(light: 0xB42332, dark: 0xFFB3BC)
    static let keep = focus
    static let keepSurface = focus.opacity(0.08)
    static let muted = focus.opacity(0.12)
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .foregroundStyle(isEnabled ? CKColor.onFocus : CKColor.secondary)
            .background((destructive ? CKColor.danger : CKColor.focus).opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.12), in: RoundedRectangle(cornerRadius: 16))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
            .layoutProbe("primaryAction")
    }
}

struct CKSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal, 12).padding(.vertical, 4)
            .foregroundStyle(isEnabled ? CKColor.focus : CKColor.secondary)
            .background(CKColor.focus.opacity(configuration.isPressed ? 0.12 : 0.04), in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(CKColor.focus.opacity(isEnabled ? 0.4 : 0.14), lineWidth: 1) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct CKIconBadge: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol).font(.system(size: 24, weight: .semibold))
            .foregroundStyle(CKColor.focus).frame(width: 44, height: 44)
            .background(CKColor.keepSurface, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
    }
}

private struct CKSurface: ViewModifier {
    let tinted: Bool
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background {
                RoundedRectangle(cornerRadius: 22).fill(CKColor.surface)
                    .overlay { if tinted { RoundedRectangle(cornerRadius: 22).fill(CKColor.keepSurface) } }
            }
            .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(CKColor.secondary.opacity(0.14), lineWidth: 1) }
    }
}

struct CKPanel<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View { content.modifier(CKSurface(tinted: false)) }
}

struct CKPanelGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            configuration.label.font(.headline)
            configuration.content.frame(maxWidth: .infinity, alignment: .leading)
        }.modifier(CKSurface(tinted: false))
    }
}

struct CKSectionHeading: View {
    let title: String
    let symbol: String
    var body: some View {
        Label(title, systemImage: symbol).font(.headline).foregroundStyle(CKColor.ink).textCase(nil)
    }
}

extension View {
    func ckPanel(tinted: Bool = false) -> some View { modifier(CKSurface(tinted: tinted)) }
    func ckScreen() -> some View {
        foregroundStyle(CKColor.ink).tint(CKColor.focus)
            .groupBoxStyle(CKPanelGroupBoxStyle()).scrollContentBackground(.hidden)
            .background(CKColor.canvas)
    }
    func ckList() -> some View {
        listStyle(.insetGrouped).listRowSeparatorTint(CKColor.secondary.opacity(0.14)).ckScreen()
    }
}

struct PrivacyPill: View {
    var body: some View {
        Label(L10n.text("Analyzed on your iPhone"), systemImage: "checkmark.shield")
            .font(.subheadline.weight(.semibold)).foregroundStyle(CKColor.keep)
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(CKColor.keepSurface, in: Capsule())
            .accessibilityElement(children: .combine)
    }
}
