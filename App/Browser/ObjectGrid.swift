import S3Core
import SwiftUI
import UniformTypeIdentifiers

/// System icons by file type. The contents aren't looked at, since that would download every object in view.
@MainActor enum TypeIcon {
    private static var known: [String: NSImage] = [:]

    static func icon(for row: Row) -> NSImage {
        let key = switch row.kind {
        case .bucket: "/bucket"
        case .folder: "/folder"
        case .object: (row.name as NSString).pathExtension.lowercased()
        }
        if let icon = known[key] { return icon }
        let icon = switch row.kind {
        // The system's own icon for a volume looks like a folder.
        case .bucket: NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 128, weight: .light).applying(.init(paletteColors: [.secondaryLabelColor])))!
        case .folder: NSWorkspace.shared.icon(for: .folder)
        case .object: NSWorkspace.shared.icon(for: key.isEmpty ? .data : UTType(filenameExtension: key) ?? .data)
        }
        known[key] = icon
        return icon
    }
}

/// Objects as icons, or as one strip for Gallery.
struct ObjectGrid: NSViewRepresentable {
    let browser: BrowserModel
    let listing: Listing
    var isStrip = false

    static let stripHeight = 112.0

    func makeCoordinator() -> Coordinator { Coordinator(browser, listing, isStrip: isStrip) }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = isStrip ? .horizontal : .vertical
        layout.itemSize = isStrip ? NSSize(width: 88, height: 88) : NSSize(width: 116, height: 118)
        layout.minimumInteritemSpacing = isStrip ? 4 : 10
        layout.minimumLineSpacing = isStrip ? 4 : 10
        layout.sectionInset = isStrip ? NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12) : NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)

        let grid = KeyGrid(), coordinator = context.coordinator
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.register(ObjectItem.self, forItemWithIdentifier: ObjectItem.identifier)
        grid.dataSource = coordinator
        grid.delegate = coordinator
        grid.setAccessibilityLabel("Objects")
        grid.onKey = { [weak coordinator] in coordinator?.browser.handle($0) ?? false }
        grid.onOpen = { [weak coordinator] in coordinator?.open($0) }
        grid.onMenu = { [weak coordinator] in coordinator?.menu($0) }
        coordinator.grid = grid

        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = !isStrip
        scroll.hasHorizontalScroller = isStrip
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(rows: listing.rows, version: listing.version, selection: listing.selection)
    }

    @MainActor final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let browser: BrowserModel
        weak var grid: NSCollectionView?
        private let listing: Listing
        private let isStrip: Bool
        private var rows: [Row] = []
        private var version = -1

        init(_ browser: BrowserModel, _ listing: Listing, isStrip: Bool) {
            self.browser = browser
            self.listing = listing
            self.isStrip = isStrip
        }

        func update(rows new: [Row], version: Int, selection: Set<Row.ID>) {
            guard let grid else { return }
            if version != self.version {
                self.version = version
                rows = new
                grid.reloadData()
                if !listing.keepsPosition { grid.scroll(.zero) }
            } else if new.count > rows.count {
                let added = rows.count..<new.count
                rows = new
                grid.insertItems(at: Set(added.map { IndexPath(item: $0, section: 0) }))
            }
            guard selected() != selection else { return }
            let paths = Set(rows.indices.filter { selection.contains(rows[$0].id) }.map { IndexPath(item: $0, section: 0) })
            grid.selectionIndexPaths = paths
            guard let first = paths.min() else { return }
            // The items have no place yet when the view has just been made.
            Task { grid.scrollToItems(at: [first], scrollPosition: isStrip ? .centeredHorizontally : .nearestHorizontalEdge) }
        }

        private func selected() -> Set<Row.ID> {
            Set((grid?.selectionIndexPaths ?? []).compactMap { rows.indices.contains($0.item) ? rows[$0.item].id : nil })
        }

        func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }

        func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
            let item = view.makeItem(withIdentifier: ObjectItem.identifier, for: path)
            if let item = item as? ObjectItem, rows.indices.contains(path.item) { item.show(rows[path.item], isSmall: isStrip) }
            return item
        }

        // Called for the user's changes only, not for those made in `update`.
        func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { listing.selection = selected() }
        func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { listing.selection = selected() }

        func open(_ path: IndexPath) { if rows.indices.contains(path.item) { browser.open(rows[path.item]) } }

        func menu(_ path: IndexPath) -> NSMenu? {
            guard rows.indices.contains(path.item) else { return nil }
            let menu = NSMenu()
            RowMenu.fill(menu, for: rows[path.item], in: listing, of: browser)
            return menu
        }

        @objc func scrolled() {
            guard let grid, !rows.isEmpty else { return }
            let visible = grid.visibleRect, size = grid.bounds.size
            // Two screens before the end.
            let isNear = isStrip ? visible.maxX > size.width - 2 * visible.width : visible.maxY > size.height - 2 * visible.height
            if isNear { listing.loadMore() }
        }
    }
}

private final class KeyGrid: NSCollectionView {
    var onKey: ((NSEvent) -> Bool)?
    var onOpen: ((IndexPath) -> Void)?
    var onMenu: ((IndexPath) -> NSMenu?)?

    private func path(_ event: NSEvent) -> IndexPath? { indexPathForItem(at: convert(event.locationInWindow, from: nil)) }

    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, let path = path(event) { onOpen?(path) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { path(event).flatMap { onMenu?($0) } }
}

private final class ObjectItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("object")
    private let picture = NSImageView(), label = NSTextField(wrappingLabelWithString: ""), plate = NSBox()
    private var pictureSize: NSLayoutConstraint?

    override func loadView() {
        view = NSView()
        plate.boxType = .custom
        plate.borderWidth = 0
        plate.cornerRadius = 6
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byCharWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.isSelectable = false
        picture.imageScaling = .scaleProportionallyUpOrDown
        for part in [plate, picture, label] {
            part.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(part)
        }
        let size = picture.heightAnchor.constraint(equalToConstant: 64)
        pictureSize = size
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: view.topAnchor, constant: 4), picture.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            size, picture.widthAnchor.constraint(equalTo: picture.heightAnchor),
            label.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 6), label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -8),
            plate.topAnchor.constraint(equalTo: label.topAnchor, constant: -2), plate.bottomAnchor.constraint(equalTo: label.bottomAnchor, constant: 2),
            plate.leadingAnchor.constraint(equalTo: label.leadingAnchor, constant: -4), plate.trailingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
        ])
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.cell)
    }

    func show(_ row: Row, isSmall: Bool) {
        picture.image = TypeIcon.icon(for: row)
        pictureSize?.constant = isSmall ? 48 : 64
        label.stringValue = row.name
        label.font = .systemFont(ofSize: isSmall ? 11 : 12)
        label.maximumNumberOfLines = isSmall ? 1 : 2
        label.lineBreakMode = isSmall ? .byTruncatingMiddle : .byCharWrapping
        view.toolTip = row.name
        let kind = switch row.kind { case .bucket: "bucket"; case .folder: "folder"; case .object(let object): object.size.formatted(.byteCount(style: .file, spellsOutZero: false)) }
        view.setAccessibilityLabel("\(row.name), \(kind)")
        mark()
    }

    override var isSelected: Bool { didSet { mark() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { mark() } }

    private func mark() {
        let isMarked = isSelected ? highlightState != .forDeselection : highlightState == .forSelection
        plate.fillColor = isMarked ? .selectedContentBackgroundColor : .clear
        label.textColor = isMarked ? .alternateSelectedControlTextColor : .labelColor
        view.setAccessibilitySelected(isMarked)
    }
}

/// A large preview of the selected object above a strip of all of them.
struct GalleryView: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel
    @State private var model = PreviewModel()

    private var location: ObjectLocation? { browser.selectedObjects.first.flatMap { browser.location($0.key) } }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if location != nil {
                    PreviewView(model: model, isEmbedded: true) { browser.download() }
                } else if let row = browser.selectedRows.first {
                    VStack(spacing: 10) {
                        Image(nsImage: TypeIcon.icon(for: row)).resizable().scaledToFit().frame(maxWidth: 160, maxHeight: 160).accessibilityHidden(true)
                        Text(row.name).font(.title3.weight(.medium)).lineLimit(2).textSelection(.enabled)
                        Button("Open") { browser.open(row) }
                    }
                    .padding()
                } else {
                    Text("Select an object to preview it").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            ObjectGrid(browser: browser, listing: browser.listing, isStrip: true).frame(height: ObjectGrid.stripHeight)
        }
        .onChange(of: location, initial: true) { model.show(location, app: app) }
        .onChange(of: browser.listing.version, initial: true) {
            if browser.selection.isEmpty, let first = browser.rows.first { browser.selection = [first.id] }
        }
        .onDisappear { model.close() }
    }
}
