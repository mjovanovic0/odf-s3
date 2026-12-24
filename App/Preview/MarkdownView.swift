import SwiftUI

/// Rendered Markdown in a text view. Nothing is loaded and nothing runs: images show their description,
/// and HTML shows as text.
struct MarkdownView: NSViewRepresentable {
    let source: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.drawsBackground = false
            view.usesFindBar = true
            view.textContainerInset = NSSize(width: 20, height: 18)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, context.coordinator.source != source else { return }
        context.coordinator.source = source
        view.textStorage?.setAttributedString(Self.render(source))
        view.scrollToBeginningOfDocument(nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var source: String? }

    static func render(_ source: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: source, options: options) else { return NSAttributedString(string: source) }
        let result = NSMutableAttributedString()
        var lastBlock: Int?, lastItem: Int?, lastRow: Int?

        for run in parsed.runs {
            let parts = run.presentationIntent?.components ?? []
            var size = NSFont.systemFontSize, weight = NSFont.Weight.regular, isCode = false, isQuote = false, isTable = false
            var lists = 0, marker: String?, item: Int?, row: Int?, rule = false
            for part in parts {
                switch part.kind {
                case .header(let level):
                    size = [24, 19, 16, 14, 13, 13][min(max(level, 1), 6) - 1]
                    weight = .semibold
                case .codeBlock: isCode = true
                case .blockQuote: isQuote = true
                case .listItem(let ordinal): if item == nil { item = part.identity; marker = "\(ordinal)." }
                case .orderedList: lists += 1
                case .unorderedList:
                    lists += 1
                    if lists == 1 { marker = "•" }
                case .table: isTable = true
                case .tableHeaderRow: row = part.identity; weight = .semibold
                case .tableRow: row = part.identity
                case .thematicBreak: rule = true
                default: break
                }
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = lists > 0 || isTable ? 4 : 10
            paragraph.lineSpacing = 2
            let indent = CGFloat(lists) * 22 + (isQuote ? 18 : 0) + (isCode ? 12 : 0)
            paragraph.headIndent = indent
            paragraph.firstLineHeadIndent = lists > 0 ? indent - 18 : indent
            if lists > 0 { paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)] }
            if isTable { paragraph.tabStops = (1...12).map { NSTextTab(textAlignment: .left, location: CGFloat($0) * 150) } }

            let inline = run.inlinePresentationIntent ?? []
            if inline.contains(.stronglyEmphasized) { weight = .semibold }
            var font = isCode || inline.contains(.code) ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
            if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            var style: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph, .foregroundColor: isQuote ? NSColor.secondaryLabelColor : .labelColor]
            if isCode || inline.contains(.code) { style[.backgroundColor] = NSColor.quaternarySystemFill }
            if inline.contains(.strikethrough) { style[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link, ["http", "https", "mailto"].contains(link.scheme?.lowercased()) { style[.link] = link }

            var text = String(parsed[run.range].characters)
            if run.imageURL != nil { text = "[Image: \(text)]" }
            if rule { text = "――――――――" }
            let block = parts.first?.identity
            if block != lastBlock {
                if isTable, row == lastRow, row != nil { text = "\t" + text }
                else if result.length > 0, !result.string.hasSuffix("\n") { result.append(NSAttributedString(string: "\n", attributes: style)) }
                if let marker, item != lastItem { text = marker + "\t" + text }
            }
            (lastBlock, lastItem, lastRow) = (block, item, row)
            result.append(NSAttributedString(string: text, attributes: style))
        }
        return result
    }
}
