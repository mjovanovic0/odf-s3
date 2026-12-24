import AppKit
import SwiftUI

/// PatternFly 6.7 design values, light and dark, from its published tokens (MIT licence).
enum PF {
    static let page = dynamic(0xF2F2F2, 0x151515), card = dynamic(0xFFFFFF, 0x292929)
    static let border = dynamic(0xE0E0E0, 0x4D4D4D), controlBorder = dynamic(0x8C8C8C, 0xA3A3A3)
    static let text = dynamic(0x151515, 0xFFFFFF), subtle = dynamic(0x4D4D4D, 0xC7C7C7), icon = dynamic(0x707070, 0xA3A3A3)
    static let hover = dynamic(0xC7C7C7, 0xC7C7C7, 0.25, 0.15)
    static let danger = dynamic(0xB1380B, 0xF0561D), dangerText = dynamic(0xB1380B, 0xF89B78)
    static let warning = dynamic(0xDCA614, 0xFFCC17), success = dynamic(0x3D7317, 0x87BB62), info = dynamic(0x5E40BE, 0xB6A6E9)
    static let teal = dynamic(0x147878, 0x63BDBD), onStatus = dynamic(0xFFFFFF, 0x1F1F1F)

    /// The accent colour of macOS when the user chose one, otherwise PatternFly's blue.
    static var brand: NSColor { usesSystemAccent ? .controlAccentColor : dynamic(0x0066CC, 0x92C5F9) }
    static var link: NSColor { usesSystemAccent ? .controlAccentColor : dynamic(0x0066CC, 0xB9DAFC) }
    static var usesSystemAccent: Bool { UserDefaults.standard.object(forKey: "AppleAccentColor") != nil }
    /// Black or white, whichever reads better on the brand colour. The user can choose yellow.
    static var onBrand: NSColor {
        NSColor(name: nil) { appearance in
            var isLight = false
            appearance.performAsCurrentDrawingAppearance {
                guard let color = brand.usingColorSpace(.sRGB) else { return }
                func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
                isLight = 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent) > 0.3
            }
            return isLight ? hex(0x151515) : .white
        }
    }

    static let radius = 16.0, smallRadius = 6.0
    /// The bar at the bottom of a panel. Panels side by side need the same one, so that their lines meet.
    static let barHeight = 38.0

    enum Face: String { case regular = "RedHatText-Regular", medium = "RedHatText-Medium", semibold = "RedHatText-SemiBold", display = "RedHatDisplay-SemiBold", mono = "RedHatMono-Regular" }
    static func font(_ face: Face, _ size: CGFloat) -> NSFont { NSFont(name: face.rawValue, size: size) ?? .systemFont(ofSize: size) }

    private static func hex(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: alpha)
    }
    private static func dynamic(_ light: Int, _ dark: Int, _ lightAlpha: CGFloat = 1, _ darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? hex(dark, darkAlpha) : hex(light, lightAlpha) }
    }
}

// These replace what the same names mean in SwiftUI, so every view gets the fonts and colours without asking for them.
extension Font {
    static var body: Font { .custom("RedHatText-Regular", size: 13.5) }
    static var callout: Font { .custom("RedHatText-Regular", size: 12.5) }
    static var caption: Font { .custom("RedHatText-Regular", size: 11.5) }
    static var headline: Font { .custom("RedHatText-SemiBold", size: 13.5) }
    static var title2: Font { .custom("RedHatDisplay-SemiBold", size: 20) }
    static var title3: Font { .custom("RedHatDisplay-SemiBold", size: 17) }
}

extension ShapeStyle where Self == Color {
    static var red: Color { Color(nsColor: PF.dangerText) }
    static var orange: Color { Color(nsColor: PF.warning) }
}

extension View {
    /// Fonts, colours and buttons for one window or sheet.
    func patternFly() -> some View {
        font(.body).tint(Color(nsColor: PF.brand)).buttonStyle(PFButtonStyle())
    }
}

/// PatternFly's round buttons. The default button of a sheet is the primary one, and a destructive one is red.
struct PFButtonStyle: ButtonStyle {
    var isPrimary = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, isPrimary: isPrimary) }

    private struct Face: View {
        let configuration: Configuration
        let isPrimary: Bool
        @Environment(\.keyboardShortcut) private var shortcut
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var size
        @State private var isHovered = false

        var body: some View {
            let isFilled = isPrimary || shortcut == .defaultAction, isDanger = configuration.role == .destructive
            let isSmall = size == .small || size == .mini
            let color = Color(nsColor: isDanger ? PF.danger : PF.brand)
            configuration.label
                .font(.custom("RedHatText-Medium", size: isSmall ? 12 : 13.5)).lineLimit(1)
                .foregroundStyle(!isEnabled ? Color(nsColor: PF.icon) : isFilled ? Color(nsColor: isDanger ? PF.onStatus : PF.onBrand) : Color(nsColor: isDanger ? PF.dangerText : PF.link))
                .padding(.horizontal, isSmall ? 10 : 16).padding(.vertical, isSmall ? 3 : 6)
                .background {
                    if isFilled { Capsule().fill(isEnabled ? color : Color(nsColor: PF.hover)).brightness(isHovered && isEnabled ? -0.08 : 0) }
                    else { Capsule().fill(Color(nsColor: PF.hover)).opacity(isHovered && isEnabled ? 1 : 0) }
                }
                .overlay { if !isFilled { Capsule().strokeBorder(isEnabled && isHovered ? color : Color(nsColor: PF.border), lineWidth: 1) } }
                .opacity(configuration.isPressed ? 0.75 : 1)
                .contentShape(Capsule()).contentShape(.focusEffect, Capsule())
                .onHover { isHovered = $0 }
        }
    }
}

enum PFStatus {
    case info, warning, danger, success
    private var nsColor: NSColor { switch self { case .info: PF.info; case .warning: PF.warning; case .danger: PF.danger; case .success: PF.success } }
    var color: Color { Color(nsColor: nsColor) }
    var symbol: String { switch self { case .info: "info.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .danger: "exclamationmark.circle.fill"; case .success: "checkmark.circle.fill" } }
}

/// A message in the page, with an optional button.
struct PFAlert<Actions: View>: View {
    let status: PFStatus
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
            actions.controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .overlay { RoundedRectangle(cornerRadius: PF.smallRadius).strokeBorder(status.color, lineWidth: 1) }
    }
}

/// A small pill, as for a status or a tag.
struct PFLabel: View {
    let text: String
    var symbol: String?
    var color: Color = Color(nsColor: PF.icon)

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).foregroundStyle(color).imageScale(.small).accessibilityHidden(true) }
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .font(.caption).padding(.horizontal, 8).padding(.vertical, 2.5)
        .background(color.opacity(0.12), in: .capsule).overlay { Capsule().strokeBorder(color.opacity(0.45), lineWidth: 1) }
        .help(text)
    }
}

/// The round letters that the OpenShift console puts before a resource.
struct ResourceBadge: View {
    let isBucket: Bool
    var size = 11.0

    var body: some View {
        Text(verbatim: isBucket ? "B" : "S3").font(.custom("RedHatText-SemiBold", size: size)).foregroundStyle(Color(nsColor: PF.onStatus))
            .padding(.horizontal, size * 0.55).padding(.vertical, size * 0.12).frame(minWidth: size * 2.1)
            .background(Color(nsColor: isBucket ? PF.teal : PF.info), in: .capsule).accessibilityHidden(true)
    }
}
