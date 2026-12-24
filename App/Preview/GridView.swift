import SwiftUI

/// A plain table of text, for CSV files and archive listings.
struct GridView: NSViewRepresentable {
    let titles: [String]
    let rows: [[String]]
    var widths: [CGFloat] = []

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = .solidVerticalGridLineMask
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView, context.coordinator.titles != titles || context.coordinator.rows != rows else { return }
        context.coordinator.titles = titles
        context.coordinator.rows = rows
        table.tableColumns.forEach(table.removeTableColumn)
        // Rows may be longer than the header. Past 200 columns nobody reads on.
        for index in 0..<min(200, max(titles.count, rows.prefix(100).map(\.count).max() ?? 0)) {
            let column = NSTableColumn(identifier: .init("\(index)"))
            column.title = titles.indices.contains(index) ? titles[index] : ""
            column.width = widths.indices.contains(index) ? widths[index] : 140
            table.addTableColumn(column)
        }
        table.reloadData()
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var titles: [String] = [], rows: [[String]] = []

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let index = Int(column.identifier.rawValue) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField ?? {
                let new = NSTextField(labelWithString: "")
                new.identifier = column.identifier
                new.lineBreakMode = .byTruncatingTail
                new.isSelectable = true
                return new
            }()
            let text = rows[row].indices.contains(index) ? rows[row][index] : ""
            cell.stringValue = text
            cell.toolTip = text.count > 20 ? text : nil
            return cell
        }
    }
}
