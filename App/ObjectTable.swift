import S3Core
import SwiftUI

/// The object list. An AppKit table, because it stays fast with hundreds of thousands of rows.
struct ObjectTable: NSViewRepresentable {
    let browser: BrowserModel

    func makeCoordinator() -> Coordinator { Coordinator(browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = KeyTable()
        for (id, title, width, minimum) in [("name", "Name", 420.0, 160.0), ("size", "Size", 90, 60), ("modified", "Modified", 170, 100)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            if id == "size" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.style = .inset
        table.rowHeight = 26
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = .solidHorizontalGridLineMask
        table.setAccessibilityLabel("Objects")
        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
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
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(rows: browser.rows, listing: browser.listing, selection: browser.selection)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let browser: BrowserModel
        weak var table: NSTableView?
        private var rows: [Row] = []
        private var listing = -1
        private var isUpdating = false

        init(_ browser: BrowserModel) { self.browser = browser }

        func update(rows new: [Row], listing: Int, selection: Set<Row.ID>) {
            guard let table else { return }
            isUpdating = true
            defer { isUpdating = false }
            if listing != self.listing {
                self.listing = listing
                rows = new
                table.reloadData()
                if !new.isEmpty { table.scrollRowToVisible(0) }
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

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
            guard let id = column?.identifier, rows.indices.contains(index) else { return nil }
            let row = rows[index]
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.makeCell(id)
            switch id.rawValue {
            case "name":
                cell.textField?.stringValue = row.name
                cell.textField?.toolTip = row.name
                let symbol = switch row.kind { case .bucket: "externaldrive"; case .folder: "folder.fill"; case .object: "doc" }
                cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                cell.imageView?.contentTintColor = row.kind == .folder ? .controlAccentColor : .secondaryLabelColor
            case "size":
                cell.textField?.stringValue = switch row.kind {
                case .bucket: "Bucket"
                case .folder: "Folder"
                case .object(let object): object.size.formatted(.byteCount(style: .file, spellsOutZero: false))
                }
                cell.textField?.textColor = row.object == nil ? .secondaryLabelColor : .labelColor
            default:
                cell.textField?.stringValue = row.modified?.formatted(date: .abbreviated, time: .shortened) ?? ""
            }
            return cell
        }

        private static func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView(), text = NSTextField(labelWithString: "")
            cell.identifier = id
            text.lineBreakMode = .byTruncatingMiddle
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            var start = cell.leadingAnchor, gap = 2.0
            if id.rawValue == "name" {
                let image = NSImageView()
                image.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(image)
                cell.imageView = image
                NSLayoutConstraint.activate([image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                             image.centerYAnchor.constraint(equalTo: cell.centerYAnchor), image.widthAnchor.constraint(equalToConstant: 18)])
                start = image.trailingAnchor
                gap = 6
            } else {
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                if id.rawValue == "size" { text.alignment = .right }
            }
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: start, constant: gap),
                                         text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                         text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
            column?.identifier.rawValue == "name" && rows.indices.contains(row) ? rows[row].name : nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else { return }
            browser.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        }

        @objc func scrolled() {
            guard let table, !rows.isEmpty else { return }
            let visible = table.rows(in: table.visibleRect)
            if visible.location + visible.length > rows.count - 200 { browser.loadMore() }
        }

        @objc func openClicked() {
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            browser.open(rows[table.clickedRow])
        }

        func handle(_ event: NSEvent) -> Bool {
            let command = event.modifierFlags.contains(.command)
            switch event.specialKey {
            case .carriageReturn?, .enter?: break
            case .downArrow? where command: break
            case .upArrow? where command:
                browser.goUp()
                return true
            default:
                guard event.charactersIgnoringModifiers == " " else { return false }
                browser.preview()
                return true
            }
            if let row = browser.selectedRows.first, browser.selection.count == 1 { browser.open(row) }
            return true
        }

        // MARK: Right-click menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, rows.indices.contains(table.clickedRow) else { return }
            // Like Finder: a click outside the selection acts on the clicked row only.
            let clicked = rows[table.clickedRow]
            if !browser.selection.contains(clicked.id) { browser.selection = [clicked.id] }
            let browser = browser, selected = browser.selectedRows
            func add(_ title: String, _ action: @escaping @MainActor () -> Void) { menu.addItem(ActionItem(title, action)) }
            let several = selected.count > 1
            if clicked.object == nil, !several { add("Open") { browser.open(clicked) } }
            if clicked.object != nil {
                if !several { add("Preview") { browser.preview() } }
                add(several ? "Download \(browser.selectedObjects.count) objects" : "Download") { browser.download() }
                menu.addItem(.separator())
            }
            if clicked.kind == .bucket {
                add("Copy name") { Clipboard.copy(selected.map(\.name).joined(separator: "\n")) }
                add("Copy S3 URI") { Clipboard.copy(selected.map { "s3://\($0.name)" }.joined(separator: "\n")) }
                if !several, browser.connection?.openedBuckets?.contains(clicked.name) == true {
                    menu.addItem(.separator())
                    add("Remove from this list") { browser.forgetBucket(clicked.name) }
                }
            } else {
                add(several ? "Copy keys" : clicked.object == nil ? "Copy prefix" : "Copy key") { Clipboard.copy(selected.map(\.id).joined(separator: "\n")) }
                add(several ? "Copy S3 URIs" : "Copy S3 URI") {
                    Clipboard.copy(selected.compactMap { browser.location($0.id)?.uri }.joined(separator: "\n"))
                }
            }
        }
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
