import PreviewCore
import SwiftUI

struct FoldCommand: Equatable {
    var foldsAll = false
    var number = 0
}

/// Text with line numbers, colours, folding and search.
struct CodeView: NSViewRepresentable {
    let text: String
    let kind: FileKind
    var folding = FoldCommand()
    var firstLine = 1
    /// The line to select, once.
    var target: Int?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isRichText = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.autoresizingMask = .width
        view.setAccessibilityLabel("File contents")
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        scroll.clipsToBounds = true
        let ruler = LineRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.clientView = view
        ruler.clipsToBounds = true
        ruler.coordinator = context.coordinator
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = kind != .binary
        scroll.rulersVisible = kind != .binary
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(ruler, selector: #selector(LineRuler.refresh), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        context.coordinator.view = view
        context.coordinator.ruler = ruler
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(text, kind, folding, firstLine, target) }

    static func find(in window: NSWindow) {
        func text(in view: NSView?) -> NSTextView? {
            guard let view else { return nil }
            if let text = view as? NSTextView, text.usesFindBar { return text }
            for child in view.subviews { if let found = text(in: child) { return found } }
            return nil
        }
        guard let view = text(in: window.contentView) else { return }
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        window.makeFirstResponder(view)
        view.performTextFinderAction(item)
    }

    @MainActor final class Coordinator {
        weak var view: NSTextView?
        weak var ruler: LineRuler?
        private var text: String?
        private var kind = FileKind.text
        private var command = FoldCommand()
        private var lines: [Substring] = []
        private(set) var regions: [Int: Int] = [:]
        private(set) var folded: Set<Int> = []
        /// Which line of the file each visible line is, and where it starts in the shown text.
        private(set) var visible: [(line: Int, start: Int)] = []
        private(set) var firstLine = 1
        private var target: Int?

        func update(_ text: String, _ kind: FileKind, _ command: FoldCommand, _ firstLine: Int, _ target: Int?) {
            if text != self.text || kind != self.kind || firstLine != self.firstLine || target != self.target {
                (self.firstLine, self.target) = (firstLine, target)
                self.text = text
                self.kind = kind
                self.command = command
                lines = text.split(omittingEmptySubsequences: false) { $0.isNewline }
                if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
                regions = Folding.regions(lines, as: kind)
                folded = []
                // One endless line, as in minified files, has to wrap to be readable.
                wrap(lines.contains { $0.utf8.count > 5000 })
                render()
                view?.scrollToBeginningOfDocument(nil)
                if let target, visible.indices.contains(target - firstLine) {
                    let range = NSRange(location: visible[target - firstLine].start, length: lines[target - firstLine].utf16.count)
                    // The view has no size before it is in a window.
                    Task { [weak view] in
                        view?.setSelectedRange(range)
                        view?.scrollRangeToVisible(range)
                        view?.showFindIndicator(for: range)
                    }
                }
            } else if command != self.command {
                self.command = command
                // The outermost level stays open, or only one line would be left.
                folded = command.foldsAll ? Set(regions.keys.filter { $0 != 0 || regions[0] != lines.count - 2 }) : []
                render()
            }
        }

        func toggle(_ line: Int) {
            if folded.remove(line) == nil { folded.insert(line) }
            render()
        }

        private func wrap(_ wraps: Bool) {
            guard let view, let container = view.textContainer else { return }
            view.isHorizontallyResizable = !wraps
            container.widthTracksTextView = wraps
            container.size = NSSize(width: wraps ? view.enclosingScrollView?.contentSize.width ?? 600 : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        }

        private func render() {
            guard let view, let storage = view.textStorage else { return }
            var shown = "", start = 0, index = 0
            visible = []
            while index < lines.count {
                visible.append((index, start))
                var line = String(lines[index])
                let next: Int
                if folded.contains(index), let end = regions[index] {
                    line += " …"
                    next = end + 1
                } else { next = index + 1 }
                if next < lines.count { line += "\n" }
                shown += line
                start += line.utf16.count
                index = next
            }
            let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            let result = NSMutableAttributedString(string: shown, attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
            for (range, style) in Highlight.spans(in: shown, as: kind) { result.addAttribute(.foregroundColor, value: Self.color(style), range: range) }
            storage.setAttributedString(result)
            ruler?.lineCount = lines.count + firstLine - 1
            ruler?.needsDisplay = true
        }

        private static func color(_ style: Highlight.Style) -> NSColor {
            switch style {
            case .name: name
            case .value: value
            case .comment: .secondaryLabelColor
            case .keyword: keyword
            }
        }
        // Darker than the system colours in light mode, where those are too pale for small text.
        private static let name = pair(0x0B5CAD, 0x6CB2FF), value = pair(0x1B5E20, 0x7FD88A), keyword = pair(0x8A3FA0, 0xD9A0EA)
        private static func pair(_ light: Int, _ dark: Int) -> NSColor {
            NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
            }
        }
    }
}

/// Line numbers, and triangles that fold.
final class LineRuler: NSRulerView {
    weak var coordinator: CodeView.Coordinator?
    var lineCount = 0 { didSet { ruleThickness = CGFloat(max(2, "\(lineCount)".count)) * 7.5 + 30 } }

    @objc func refresh() { needsDisplay = true }

    /// Calls `body` with each line on screen and where it is. Works from the text's own layout.
    private func eachVisibleLine(_ body: (_ line: Int, _ top: CGFloat, _ height: CGFloat) -> Void) {
        guard let coordinator, let view = clientView as? NSTextView, let layout = view.layoutManager, let container = view.textContainer,
              !coordinator.visible.isEmpty, layout.numberOfGlyphs > 0 else { return }
        let origin = view.textContainerOrigin, area = view.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let characters = layout.characterRange(forGlyphRange: layout.glyphRange(forBoundingRect: area, in: container), actualGlyphRange: nil)
        let entries = coordinator.visible
        var low = 0, high = entries.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if entries[middle].start <= characters.location { low = middle } else { high = middle - 1 }
        }
        for entry in entries[low...] {
            if entry.start > NSMaxRange(characters) { break }
            let glyph = layout.glyphIndexForCharacter(at: entry.start)
            let rect = glyph < layout.numberOfGlyphs ? layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil) : layout.extraLineFragmentRect
            body(entry.line, convert(NSPoint(x: 0, y: rect.minY + origin.y), from: view).y, rect.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let coordinator else { return }
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
        eachVisibleLine { line, top, height in
            let number = "\(line + coordinator.firstLine)" as NSString, size = number.size(withAttributes: style)
            number.draw(at: NSPoint(x: bounds.width - size.width - 18, y: top + (height - size.height) / 2 - 1), withAttributes: style)
            guard coordinator.regions[line] != nil else { return }
            let mark = (coordinator.folded.contains(line) ? "▸" : "▾") as NSString, markSize = mark.size(withAttributes: style)
            mark.draw(at: NSPoint(x: bounds.width - 13, y: top + (height - markSize.height) / 2 - 1), withAttributes: style)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        var clicked: Int?
        eachVisibleLine { line, top, height in if y >= top, y < top + height { clicked = line } }
        if let clicked, coordinator?.regions[clicked] != nil { coordinator?.toggle(clicked) }
    }
}
