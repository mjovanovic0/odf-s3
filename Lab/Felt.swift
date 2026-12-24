import AppKit
import SwiftUI

extension EnvironmentValues {
    /// The size of the window, so that each column draws its own part of one pattern.
    @Entry var windowSize = CGSize(width: 1000, height: 650)
}

/// Soft folds of cloth behind the whole window. The columns of a split view each need their own background,
/// so every copy draws the part of the pattern at its own place in the window.
struct Felt: View {
    @Environment(\.windowSize) private var window
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { place in
            let origin = place.frame(in: .global).origin
            Canvas { context, _ in
                context.translateBy(x: -origin.x, y: -origin.y)
                let isDark = scheme == .dark, size = window
                func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
                func gray(_ value: Double, _ opacity: Double = 1) -> Color { Color(.sRGB, white: value, opacity: opacity) }
                // Larger than the window, for the moment when it grows.
                context.fill(Path(CGRect(origin: .zero, size: size).insetBy(dx: -400, dy: -400)),
                             with: .linearGradient(Gradient(colors: isDark ? [gray(0.13), gray(0.05)] : [gray(0.95), gray(0.86)]), startPoint: point(0, 0), endPoint: point(1, 1)))
                // Each fold is light at one edge and disappears towards the other.
                func fold(_ corners: [(Double, Double)], from: (Double, Double), to: (Double, Double), light: Double) {
                    var path = Path()
                    path.addLines(corners.map { point($0.0, $0.1) })
                    path.closeSubpath()
                    let color = light > 0 ? gray(1, light * (isDark ? 0.13 : 1)) : gray(0, -light * (isDark ? 2.5 : 1))
                    context.fill(path, with: .linearGradient(Gradient(colors: [color, color.opacity(0)]), startPoint: point(from.0, from.1), endPoint: point(to.0, to.1)))
                }
                fold([(0.42, -0.1), (1.1, -0.1), (1.1, 0.5), (0.0, 0.62)], from: (0.3, 0.2), to: (0.75, 0.6), light: 0.45)
                fold([(-0.1, 0.42), (0.34, 0.0), (0.12, 1.1), (-0.1, 1.1)], from: (0.22, 0.5), to: (-0.05, 0.75), light: -0.05)
                fold([(-0.1, 0.72), (0.5, 0.5), (0.36, 1.1), (-0.1, 1.1)], from: (0.1, 0.62), to: (0.25, 1.05), light: 0.5)
                fold([(0.36, 1.1), (1.1, 0.3), (1.1, 1.1)], from: (0.72, 0.72), to: (1.0, 1.05), light: 0.6)
                fold([(0.72, -0.1), (1.1, -0.1), (1.1, 0.42)], from: (0.9, 0.12), to: (1.05, -0.05), light: -0.045)
            }
        }
        .ignoresSafeArea().accessibilityHidden(true).allowsHitTesting(false)
    }
}

extension View {
    /// The pattern behind everything in a window. Panels in it find their part of the pattern through the size.
    func feltWindow() -> some View { modifier(FeltWindow()) }

    // Every sheet, also one from a file shared with the app, gets the look of the Lab. A sheet does not take
    // the button style of its window. These replace the functions of SwiftUI that have no `onDismiss`.
    func sheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, onDismiss: nil) { content().sheetLook() }
    }

    func sheet<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(item: item, onDismiss: nil) { content($0).sheetLook() }
    }

    private func sheetLook() -> some View {
        patternFly().scrollContentBackground(.hidden).alternatingRowBackgrounds(.disabled)
            .presentationBackground { SheetBackground() }
    }

    /// A panel of PatternFly's glass theme: the pattern shows through, with a light edge and a soft shadow.
    func glassCard() -> some View { modifier(GlassCard()) }
}

private struct FeltWindow: ViewModifier {
    @State private var size = CGSize(width: 1000, height: 650)

    func body(content: Content) -> some View {
        content.background(Felt())
            .environment(\.windowSize, size)
            .background { Color.clear.ignoresSafeArea().onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 } }
    }
}

/// A sheet is one large panel. It is less transparent, because it has more text.
private struct SheetBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var isOpaque

    var body: some View { Color(nsColor: PF.card).opacity(isOpaque ? 1 : 0.7).feltWindow() }
}

private struct GlassCard: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var isOpaque
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PF.radius)
        content.clipShape(shape)
            .background {
                ZStack {
                    // Only the part outside the panel. A shadow under it would make the glass grey.
                    shape.fill(.black).shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.16), radius: 6, y: 2)
                        .overlay { shape.fill(.black).blendMode(.destinationOut) }.compositingGroup()
                    shape.fill(Color(nsColor: PF.card).opacity(isOpaque ? 1 : 0.6))
                }
            }
            .overlay { shape.strokeBorder(isOpaque ? Color(nsColor: PF.border) : .white.opacity(scheme == .dark ? 0.14 : 0.9), lineWidth: 1).allowsHitTesting(false) }
    }
}

/// Hides the lines that the split views draw between the columns. The user can still drag there.
/// SwiftUI has no setting for this. If a later macOS builds its split views differently, the lines are visible again and nothing else changes.
struct DividerHider: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Finder)?.hideSoon() }

    private final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hideSoon()
        }

        func hideSoon() {
            Task { [weak self] in
                // The inspector gets its split view a moment after the window.
                for _ in 0..<4 {
                    if let root = self?.window?.contentView { Self.hide(in: root) }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }

        private static func hide(in view: NSView) {
            if let split = view as? NSSplitView {
                for part in split.subviews where String(describing: type(of: part)).contains("Divider") { part.alphaValue = 0 }
            }
            view.subviews.forEach(hide)
        }
    }
}
