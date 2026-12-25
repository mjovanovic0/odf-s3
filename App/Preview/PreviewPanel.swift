import PreviewCore
import QuickLookUI
import S3Core
import SwiftUI

/// The preview window. Follows the selection of the window it was opened from.
@MainActor
final class PreviewPanel: NSObject, NSWindowDelegate {
    static let shared = PreviewPanel()

    private let model = PreviewModel()
    private var panel: NSPanel?
    private weak var browser: BrowserModel?
    private var monitor: Any?

    private var isOpen: Bool { panel?.isVisible == true }

    func toggle(_ location: ObjectLocation, in browser: BrowserModel) {
        if isOpen, model.location == location { panel?.close() } else { show(location, in: browser) }
    }

    /// - Parameter line: opens a text at this line.
    func show(_ location: ObjectLocation, in browser: BrowserModel, line: Int? = nil) {
        self.browser = browser
        let panel = panel ?? makePanel()
        self.panel = panel
        model.show(location, app: browser.app, line: line)
        setTitle()
        if !panel.isVisible, let main = NSApp.keyWindow, let screen = main.screen {
            let size = panel.frame.size, visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: min(max(main.frame.midX - size.width / 2, visible.minX), visible.maxX - size.width),
                                         y: min(max(main.frame.midY - size.height / 2, visible.minY), visible.maxY - size.height)))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func selectionChanged(in browser: BrowserModel) {
        guard isOpen, browser === self.browser else { return }
        guard let key = browser.selectedObjects.first?.key, let location = browser.location(key) else { return }
        model.show(location, app: browser.app)
        setTitle()
    }

    private func setTitle() { panel?.title = model.location?.name ?? "Preview" }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 420, height: 280)
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: PreviewView(model: model) { [weak self] in self?.download() }
            .patternFly().glassCard().padding([.horizontal, .bottom], 12).padding(.top, 4).feltWindow())
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
        return panel
    }

    private func download() {
        guard let browser, let location = model.location else { return }
        Downloads.ask(for: location, app: browser.app, window: panel)
    }

    /// Space and Escape close, the arrows move on, as in Finder.
    private func handle(_ event: NSEvent) -> Bool {
        guard let panel, event.window === panel, panel.attachedSheet == nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Typing in the search field stays there.
        if let text = panel.firstResponder as? NSTextView, text.isEditable { return false }
        if modifiers == .command, event.charactersIgnoringModifiers == "f" {
            CodeView.find(in: panel)
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 49, 53: panel.close()
        case 125, 124: browser?.selectObject(by: 1)
        case 126, 123: browser?.selectObject(by: -1)
        default: return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) { model.close() }
}

struct PreviewView: View {
    let model: PreviewModel
    /// Gallery has the same preview inside the window.
    var isEmbedded = false
    let download: () -> Void
    @State private var showsRaw = false
    @State private var folding = FoldCommand()

    var body: some View {
        VStack(spacing: 0) {
            bar.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if let note { Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 7)
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !isEmbedded {
                Divider()
                Text("Space to close, arrow keys for the next object").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 7)
            }
        }
        .onChange(of: model.location) { showsRaw = false }
    }

    private var hasTwoViews: Bool {
        switch model.content {
        case .markdown, .table: true
        case .text(let text): text.formatted != nil && Self.isStructured(text.kind)
        default: false
        }
    }

    private static func isStructured(_ kind: FileKind) -> Bool { [.json, .yaml, .xml, .toml].contains(kind) }

    private var note: String? {
        var parts: [String] = []
        if case .text(let text) = model.content, let problem = text.problem {
            parts.append("Not valid \(text.kind.label)\(problem.line.map { ", line \($0)" } ?? ""): \(problem.message). Showing the raw text.")
        }
        if case .archive(let listing) = model.content {
            parts.append(listing.isCut ? "The first \(listing.entries.count.formatted()) entries." : "\(listing.entries.count.formatted()) entries.")
        }
        if let cut = model.cutNote { parts.append(cut) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var bar: some View {
        HStack(spacing: 14) {
            if hasTwoViews {
                Picker("View", selection: $showsRaw) {
                    Text("Formatted").tag(false)
                    Text("Raw").tag(true)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
            }
            if let type = model.type, let object = model.object {
                Text("\(type.label), \(object.size.formatted(.byteCount(style: .file, spellsOutZero: false)))").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if case .text(let text) = model.content, Self.isStructured(text.kind) {
                Menu("Fold") {
                    Button("Fold all") { folding = FoldCommand(foldsAll: true, number: folding.number + 1) }
                    Button("Unfold all") { folding = FoldCommand(foldsAll: false, number: folding.number + 1) }
                }
                .fixedSize()
            }
            Picker("Format", selection: Binding(get: { model.chosenKind }, set: { model.choose($0) })) {
                Text("Automatic").tag(FileKind?.none)
                Divider()
                ForEach(FileKind.allCases, id: \.self) { Text($0.label).tag(FileKind?.some($0)) }
            }
            .fixedSize()
            .disabled(model.object == nil)
            Button("Download", action: download).disabled(model.location == nil)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .nothing: Color.clear
        case .loading: ProgressView().controlSize(.small)
        case .ask(let size):
            let amount = size.formatted(.byteCount(style: .file, spellsOutZero: false))
            StateView(title: "Download \(amount) to preview this file?",
                      text: "\(model.type?.label ?? "These") previews need the whole file. The temporary copy is deleted when you close the preview.") {
                Button("Download and preview") { model.downloadAnyway() }.keyboardShortcut(.defaultAction)
                Button("Save to Mac", action: download)
            }
        case .downloading(let received, let total):
            VStack {
                ProgressView(value: total == 0 ? 1 : Double(received) / Double(total)).frame(width: 260)
                Text("\(received.formatted(.byteCount(style: .file, spellsOutZero: false))) of \(total.formatted(.byteCount(style: .file, spellsOutZero: false)))").foregroundStyle(.secondary).monospacedDigit()
            }
        case .text(let text):
            if text.raw.isEmpty { Text("This file is empty").foregroundStyle(.secondary) }
            else { CodeView(text: showsRaw ? text.raw : text.formatted ?? text.raw, kind: text.kind, folding: folding, firstLine: text.firstLine, target: text.target) }
        case .markdown(let source):
            if showsRaw { CodeView(text: source, kind: .markdown, folding: folding) } else { MarkdownView(source: source) }
        case .table(let rows, let kind):
            if showsRaw { CodeView(text: rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"), kind: kind, folding: folding) }
            else { GridView(titles: rows.first ?? [], rows: Array(rows.dropFirst())) }
        case .quickLook(let url): QuickLookView(url: url)
        case .archive(let listing):
            GridView(titles: ["Name", "Size"], rows: listing.entries.map { [$0.path, $0.path.hasSuffix("/") ? "Folder" : $0.size.formatted(.byteCount(style: .file, spellsOutZero: false))] },
                     widths: [520, 90])
        case .hex(let text): CodeView(text: text, kind: .binary, folding: folding)
        case .failed(let error):
            if let connection = model.location?.connection {
                if let problem = error as? ArchiveProblem {
                    StateView(title: "The app cannot open this file", text: problem.message) { Button("Show as hex") { model.choose(.binary) } }
                } else {
                    ErrorView(error, connection: connection) { if $0 == .tryAgain { model.reload() } }
                }
            }
        }
    }
}

struct QuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        view.shouldCloseWithWindow = false
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}
