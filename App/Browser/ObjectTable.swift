import S3Core
import SwiftUI

/// The object list, or one column of Columns. An AppKit table, because it stays fast with hundreds of thousands of rows.
struct ObjectTable: NSViewRepresentable {
    let browser: BrowserModel
    let listing: Listing
    var isColumn = false

    /// Lines the names up with the title of the page.
    static let margin = 12.0

    func makeCoordinator() -> Coordinator { Coordinator(browser, listing, isColumn: isColumn) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        for (id, title, width, minimum) in [("name", "Name", isColumn ? 100.0 : 420, isColumn ? 40.0 : 160), ("size", "Size", 90, 60), ("modified", "Modified", 170, 100)].prefix(isColumn ? 1 : 3) {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            let place = NSMutableParagraphStyle()
            if id == "name", !isColumn { place.firstLineHeadIndent = Self.margin }
            place.alignment = id == "size" ? .right : .left
            column.headerCell.attributedStringValue = NSAttributedString(string: title, attributes: [.font: PF.font(.semibold, 12.5), .foregroundColor: PF.text, .paragraphStyle: place])
            table.addTableColumn(column)
        }
        table.style = isColumn ? .inset : .fullWidth
        table.rowHeight = isColumn ? 30 : 38
        table.backgroundColor = .clear
        table.gridColor = PF.border
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = false
        if isColumn { table.headerView = nil } else { table.gridStyleMask = .solidHorizontalGridLineMask }
        table.setAccessibilityLabel(isColumn ? "Contents of \(listing.prefix.isEmpty ? listing.bucket ?? "the connection" : listing.prefix)" : "Objects")
        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        // Clicking the open folder again closes what is open below it. The selection doesn't change then.
        if isColumn { table.action = #selector(Coordinator.clicked) }
        table.doubleAction = #selector(Coordinator.openClicked)
        table.onKey = { [weak coordinator] in coordinator?.handle($0) ?? false }
        let menu = NSMenu()
        menu.delegate = coordinator
        table.menu = menu
        coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // Sideways scrolling belongs to the row of columns.
        if isColumn { scroll.horizontalScrollElasticity = .none }
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(rows: listing.rows, version: listing.version, selection: listing.selection)
        if browser.focusRequest == listing.id { context.coordinator.takeFocus() }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let browser: BrowserModel
        weak var table: NSTableView?
        private var rows: [Row] = []
        private let listing: Listing
        private let isColumn: Bool
        private var version = -1
        private var isUpdating = false

        init(_ browser: BrowserModel, _ listing: Listing, isColumn: Bool) {
            self.browser = browser
            self.listing = listing
            self.isColumn = isColumn
        }

        func takeFocus() {
            // An empty column can't be moved through, and one that is loading gets the focus when it is ready.
            guard !rows.isEmpty else { return }
            Task {
                guard browser.focusRequest == listing.id, let table, table.window != nil else { return }
                browser.focusRequest = nil
                table.window?.makeFirstResponder(table)
                if table.selectedRow < 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
            }
        }

        func update(rows new: [Row], version: Int, selection: Set<Row.ID>) {
            guard let table else { return }
            isUpdating = true
            defer { isUpdating = false }
            if version != self.version {
                self.version = version
                rows = new
                table.reloadData()
                if !new.isEmpty, !listing.keepsPosition { table.scrollRowToVisible(0) }
            } else if new.count > rows.count {
                let added = rows.count..<new.count
                rows = new
                table.insertRows(at: IndexSet(integersIn: added))
            }
            let shown = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            if shown != selection {
                let indexes = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
                table.selectRowIndexes(indexes, byExtendingSelection: false)
                if let first = indexes.first { table.scrollRowToVisible(first) }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RowView() }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
            guard let id = column?.identifier, rows.indices.contains(index) else { return nil }
            let row = rows[index]
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id, hasArrow: isColumn)
            switch id.rawValue {
            case "name":
                cell.textField?.stringValue = row.name
                cell.textField?.toolTip = row.name
                let symbol = switch row.kind { case .bucket: "externaldrive"; case .folder: "folder.fill"; case .object: "doc" }
                cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                cell.imageView?.contentTintColor = row.kind == .bucket ? PF.teal : PF.icon
                cell.textField?.textColor = row.object == nil ? PF.link : PF.text
                if browser.app.follows.item(listing.connectionID, listing.bucket, listing.prefix)?.new.contains(row.id) == true {
                    let text = NSMutableAttributedString(string: row.name, attributes: [.font: PF.font(.semibold, 13.5), .foregroundColor: row.object == nil ? PF.link : PF.text])
                    text.append(NSAttributedString(string: "   New", attributes: [.font: PF.font(.semibold, 11.5), .foregroundColor: PF.success]))
                    cell.textField?.attributedStringValue = text
                } else { cell.textField?.font = PF.font(.regular, 13.5) }
                cell.viewWithTag(Self.arrow)?.isHidden = row.object != nil
            case "size":
                cell.textField?.stringValue = switch row.kind {
                case .bucket: "Bucket"
                case .folder: "Folder"
                case .object(let object): object.size.formatted(.byteCount(style: .file, spellsOutZero: false))
                }
                cell.textField?.textColor = row.object == nil ? PF.subtle : PF.text
            default:
                cell.textField?.stringValue = row.modified?.formatted(date: .abbreviated, time: .shortened) ?? ""
            }
            return cell
        }

        private static let arrow = 1

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier, hasArrow: Bool) -> NSTableCellView {
            let cell = NSTableCellView(), text = NSTextField(labelWithString: "")
            cell.identifier = id
            text.font = PF.font(.regular, 13.5)
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var start = cell.leadingAnchor, gap = 2.0, end = 2.0
            if hasArrow {
                let image = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Folder")!)
                image.tag = arrow
                image.symbolConfiguration = .init(pointSize: 10, weight: .medium)
                image.contentTintColor = .secondaryLabelColor
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                NSLayoutConstraint.activate([image.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2), image.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
                end = 16
            }
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: hasArrow ? 2 : ObjectTable.margin),
                                             image.centerYAnchor.constraint(equalTo: cell.centerYAnchor), image.widthAnchor.constraint(equalToConstant: 18)])
                start = image.trailingAnchor
                gap = 6
            } else {
                text.textColor = PF.text
                if id.rawValue == "size" { text.alignment = .right }
            }
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: start, constant: gap),
                                         text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -end),
                                         text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
            column?.identifier.rawValue == "name" && rows.indices.contains(row) ? rows[row].name : nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            if isColumn { browser.select(ids, in: listing) } else { listing.selection = ids }
        }

        @objc func scrolled() {
            guard let table, !rows.isEmpty else { return }
            let visible = table.rows(in: table.visibleRect)
            if visible.location + visible.length > rows.count - 200 { listing.loadMore() }
        }

        @objc func clicked() {
            guard let table, table.clickedRow >= 0, table.selectedRowIndexes == [table.clickedRow] else { return }
            browser.select([rows[table.clickedRow].id], in: listing)
        }

        @objc func openClicked() {
            // In a column, the first click opened the folder already.
            guard let table, rows.indices.contains(table.clickedRow), !isColumn || rows[table.clickedRow].object != nil else { return }
            browser.open(rows[table.clickedRow])
        }

        func handle(_ event: NSEvent) -> Bool {
            if isColumn, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
                let isFolder = listing.selection.count == 1 && rows.contains { listing.selection.contains($0.id) && $0.object == nil }
                switch event.specialKey {
                case .leftArrow?:
                    browser.moveFocus(from: listing, by: -1)
                    return true
                case .rightArrow?,
                     .carriageReturn? where isFolder,
                     .enter? where isFolder:
                    if isFolder {
                        // After going up, the folder is selected but not open.
                        if listing === browser.listing { browser.select(listing.selection, in: listing) }
                        browser.moveFocus(from: listing, by: 1)
                    }
                    return true
                default: break
                }
            }
            return browser.handle(event)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            let row = rows[table.clickedRow]
            // The menu of a folder in a column leaves the open columns alone.
            if isColumn, listing !== browser.listing || !listing.selection.contains(row.id), row.object != nil { browser.select([row.id], in: listing) }
            RowMenu.fill(menu, for: row, in: listing, of: browser)
        }
    }
}

/// PatternFly's selected row: a light fill and a bar at the start. The text keeps its colours.
private final class RowView: NSTableRowView {
    override var isEmphasized: Bool { didSet { needsDisplay = true } }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        PF.hover.setFill()
        bounds.fill(using: .sourceOver)
        (isEmphasized ? PF.brand : PF.icon).setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }
}

private final class KeyTable: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
}

@MainActor final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func chosen() { run() }
}
