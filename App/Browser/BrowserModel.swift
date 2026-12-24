import Observation
import S3Core
import SwiftUI

/// The same four as in Finder.
enum ViewStyle: String, CaseIterable, Identifiable {
    case icons, list, columns, gallery

    var id: String { rawValue }
    var title: String { "as \(rawValue.capitalized)" }
    var symbol: String {
        switch self {
        case .icons: "square.grid.2x2"
        case .list: "list.bullet"
        case .columns: "rectangle.split.3x1"
        case .gallery: "squares.below.rectangle"
        }
    }
}

/// What one window shows.
@MainActor @Observable
final class BrowserModel {
    enum Sheet: String, Identifiable { case newConnection, addCluster, refreshKeys, openBucket, openObject; var id: String { rawValue } }

    let app: AppModel
    private(set) var connectionID: S3Connection.ID?
    /// The open folder or list of buckets.
    private(set) var listing: Listing
    /// The columns to its left. Empty in the other views.
    private(set) var ancestors: [Listing] = []
    var style: ViewStyle { didSet { if style != oldValue { styleChanged() } } }
    /// The column that should take the keyboard, once it has rows.
    var focusRequest: Listing.ID?

    var sheet: Sheet?
    var showsInspector: Bool
    var showsLog: Bool

    init(app: AppModel) {
        self.app = app
        showsInspector = UserDefaults.standard.bool(forKey: Preference.opensInspector)
        showsLog = UserDefaults.standard.bool(forKey: Preference.opensLog)
        style = UserDefaults.standard.string(forKey: Preference.viewStyle).flatMap(ViewStyle.init) ?? .list
        listing = Listing(app: app)
        watch(listing)
    }

    var bucket: String? { listing.bucket }
    var prefix: String { listing.prefix }
    var filter: String { get { listing.filter } set { listing.filter = newValue } }
    var rows: [Row] { listing.rows }
    var phase: Listing.Phase { listing.phase }
    var hasMore: Bool { listing.hasMore }
    var isLoading: Bool { listing.isLoading }
    var showsPlaceholders: Bool { listing.showsPlaceholders }
    var selection: Set<Row.ID> { get { listing.selection } set { listing.selection = newValue } }
    var columns: [Listing] { ancestors + [listing] }

    private func watch(_ listing: Listing) {
        listing.onSelection = { [weak self, weak listing] in
            guard let self, self.listing === listing else { return }
            PreviewPanel.shared.selectionChanged(in: self)
        }
    }

    var connection: S3Connection? { app.connection(connectionID) }
    var selectedRows: [Row] { isLoading ? [] : rows.filter { selection.contains($0.id) } }
    var selectedObjects: [S3Object] { selectedRows.compactMap(\.object) }
    var canGoUp: Bool { !prefix.isEmpty || (bucket != nil && connection?.bucket == nil) }

    // MARK: Moving around

    func open(_ id: S3Connection.ID?) {
        connectionID = id
        guard let connection else { return clear() }
        if style == .columns {
            columns.forEach { $0.stop() }
            ancestors = []
            listing = Listing(app: app)
            watch(listing)
        }
        go(to: connection.bucket, prefix: "")
    }

    func go(to bucket: String?, prefix: String, delay: Duration = .zero) {
        guard style == .columns else { return listing.move(to: connectionID, bucket, prefix, delay: delay) }
        // Columns that are open already stay as they are.
        let old = columns, path = Self.path(to: bucket, prefix: prefix, startsAtBuckets: connection?.bucket == nil)
        let new = path.map { place in
            if let open = old.first(where: { $0.isAt(connectionID, place.bucket, place.prefix) }) { return open }
            let listing = Listing(app: app)
            watch(listing)
            listing.move(to: connectionID, place.bucket, place.prefix, delay: delay)
            return listing
        }
        for (column, next) in zip(new, new.dropFirst()) {
            column.isAncestor = true
            column.selection = [column.bucket == nil ? next.bucket ?? "" : next.prefix]
        }
        let last = new[new.count - 1]
        last.isAncestor = false
        if last !== listing { last.selection = [] }
        for column in old where !new.contains(where: { $0 === column }) { column.stop() }
        listing = last
        ancestors = new.dropLast()
    }

    /// Every place on the way to a folder, starting at the top.
    private static func path(to bucket: String?, prefix: String, startsAtBuckets: Bool) -> [(bucket: String?, prefix: String)] {
        var path: [(String?, String)] = startsAtBuckets || bucket == nil ? [(nil, "")] : []
        guard let bucket else { return path }
        path.append((bucket, ""))
        var part = ""
        for name in prefix.split(separator: "/", omittingEmptySubsequences: false).dropLast() {
            part += name + "/"
            path.append((bucket, part))
        }
        return path
    }

    private func styleChanged() {
        UserDefaults.standard.set(style.rawValue, forKey: Preference.viewStyle)
        if style == .columns {
            if connection != nil { go(to: bucket, prefix: prefix) }
        } else {
            ancestors.forEach { $0.stop() }
            ancestors = []
        }
    }

    /// The selection of one column changed. One folder opens beside it, anything else closes what is to its right.
    func select(_ ids: Set<Row.ID>, in column: Listing) {
        guard let level = columns.firstIndex(where: { $0 === column }) else { return }
        if ids.count == 1, let row = column.rows.first(where: { ids.contains($0.id) }), row.object == nil {
            let isBucket = row.kind == .bucket
            if level == columns.count - 2, listing.isAt(connectionID, isBucket ? row.id : column.bucket, isBucket ? "" : row.id) { return }
            let isKey = NSApp.currentEvent?.type == .keyDown
            return go(to: isBucket ? row.id : column.bucket, prefix: isBucket ? "" : row.id, delay: isKey ? .milliseconds(150) : .zero)
        }
        if column !== listing {
            columns[(level + 1)...].forEach { $0.stop() }
            ancestors = Array(ancestors.prefix(level))
            column.isAncestor = false
            listing = column
        }
        if column.selection != ids { column.selection = ids }
    }

    /// The right and left arrows in Columns.
    func moveFocus(from column: Listing, by step: Int) {
        guard let level = columns.firstIndex(where: { $0 === column }), columns.indices.contains(level + step) else { return }
        let target = columns[level + step]
        if step < 0 {
            // Closes what is open below the folder that gets the focus.
            go(to: column.bucket, prefix: column.prefix)
            listing.selection = []
        }
        focusRequest = target.id
    }

    func open(_ row: Row) {
        guard !isLoading else { return }
        switch row.kind {
        case .bucket: go(to: row.name, prefix: "")
        case .folder: go(to: bucket, prefix: row.id)
        case .object: preview()
        }
    }

    func goUp() {
        guard canGoUp else { return }
        let left = prefix.isEmpty ? bucket : prefix
        if prefix.isEmpty { go(to: nil, prefix: "") } else {
            go(to: bucket, prefix: prefix.dropLast().lastIndex(of: "/").map { String(prefix[...$0]) } ?? "")
        }
        if style == .columns {
            selection = left.map { [$0] } ?? []
            focusRequest = listing.id
        }
    }

    /// A connection was changed or removed in Settings.
    func connectionsChanged(from old: S3Connection?) {
        guard let connection else { return clear() }
        // Choosing another connection already loaded it.
        guard let old, old.id == connection.id, old != connection else { return }
        if old.bucket != connection.bucket || old.endpoint != connection.endpoint { return open(connection.id) }
        // Adding a trusted certificate or a remembered bucket has its own reload.
        if old.accessKey != connection.accessKey || old.secretKey != connection.secretKey || old.region != connection.region
            || old.usesPathStyle != connection.usesPathStyle { load() }
    }

    private func clear() {
        connectionID = nil
        ancestors.forEach { $0.stop() }
        ancestors = []
        listing.clear()
    }

    func load() { columns.forEach { $0.load() } }
    func loadMore() { listing.loadMore() }
    func cancelLoading() { listing.cancelLoading() }

    // MARK: Actions

    func accept(_ problem: CertificateProblem, always: Bool) {
        guard let connection else { return }
        do {
            try app.accept(problem, always: always, for: connection)
            load()
        } catch { listing.fail(error) }
    }

    func openBucket(named name: String) {
        guard var connection else { return }
        if !(connection.openedBuckets ?? []).contains(name) {
            connection.openedBuckets = (connection.openedBuckets ?? []) + [name]
            do { try app.save(connection) } catch { return listing.fail(error) }
            // The column of buckets stays open, and has a new one now.
            if style == .columns { columns.first?.load() }
        }
        go(to: name, prefix: "")
    }

    func forgetBucket(_ name: String) {
        guard var connection else { return }
        connection.openedBuckets?.removeAll { $0 == name }
        do { try app.save(connection) } catch { return listing.fail(error) }
        load()
    }

    func preview() {
        guard let object = selectedObjects.first, let location = location(object.key) else { return }
        PreviewPanel.shared.toggle(location, in: self)
    }

    func location(_ key: String) -> ObjectLocation? {
        guard let connection, let bucket else { return nil }
        return ObjectLocation(connection: connection, bucket: bucket, key: key)
    }

    func download() {
        guard let connection, let bucket else { return }
        Downloads.ask(for: selectedObjects.map { ObjectLocation(connection: connection, bucket: bucket, key: $0.key) }, app: app)
    }

    /// Moves to the next object, skipping folders. Used by the preview's arrow keys.
    func selectObject(by step: Int) {
        guard let current = rows.lastIndex(where: { selection.contains($0.id) }) else { return }
        var index = current + step
        while rows.indices.contains(index) {
            if rows[index].object != nil {
                selection = [rows[index].id]
                if index > rows.count - 50 { loadMore() }
                return
            }
            index += step
        }
    }
}

struct ObjectLocation: Equatable {
    var connection: S3Connection
    var bucket: String
    var key: String

    var name: String { key.split(separator: "/").last.map(String.init) ?? key }
    var uri: String { "s3://\(bucket)/\(key)" }
}

enum Preference {
    static let opensInspector = "opensInspector", opensLog = "opensLog", previewLimit = "previewLimitMB", viewStyle = "viewStyle"
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
