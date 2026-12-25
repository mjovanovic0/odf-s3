import SwiftUI

/// A window of its own for search and compare, with the look of the main window.
@MainActor final class ToolWindow: NSObject, NSWindowDelegate {
    private static var open: Set<ToolWindow> = []
    private let onClose: () -> Void

    private init(onClose: @escaping () -> Void) { self.onClose = onClose }

    static func show(_ title: String, size: NSSize = NSSize(width: 780, height: 560), app: AppModel, onClose: @escaping () -> Void = {}, @ViewBuilder _ content: () -> some View) {
        let keeper = ToolWindow(onClose: onClose)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = title
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 560, height: 360)
        window.delegate = keeper
        window.contentView = NSHostingView(rootView: content().environment(app).scrollContentBackground(.hidden).patternFly()
            .glassCard().padding([.horizontal, .bottom], 12).padding(.top, 4).feltWindow())
        if let main = NSApp.keyWindow { window.setFrameTopLeftPoint(NSPoint(x: main.frame.minX + 40, y: main.frame.maxY - 40)) } else { window.center() }
        open.insert(keeper)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
        Self.open.remove(self)
    }
}
