import Observation
import S3Core
import SwiftUI

/// One line of the object list.
struct Row: Identifiable, Equatable {
    enum Kind: Equatable { case bucket, folder, object(S3Object) }
    var kind: Kind
    /// The bucket name, or the full key or prefix.
    var id: String
    var name: String
    var modified: Date?

    var object: S3Object? { if case .object(let object) = kind { object } else { nil } }
}

/// What one window shows.
@MainActor @Observable
final class BrowserModel {
    enum Phase { case idle, loading, loaded, failed(any Error) }
    enum Sheet: String, Identifiable { case newConnection, addCluster, refreshKeys, openBucket, openObject; var id: String { rawValue } }

    let app: AppModel
    private(set) var connectionID: S3Connection.ID?
    private(set) var bucket: String?
    /// The open folder, ending in "/", or empty.
    private(set) var prefix = ""
    var filter = "" { didSet { if filter != oldValue { filterChanged() } } }

    private(set) var rows: [Row] = []
    /// Changes when the rows are replaced, and stays when more are added at the end.
    private(set) var listing = 0
    private(set) var phase = Phase.idle
    private(set) var hasMore = false
    private(set) var moreProblem: (any Error)?
    /// Set when the keys can't list buckets, and the list holds only the ones opened by name.
    private(set) var showsOnlyOpenedBuckets = false
    private(set) var loadingSince: Date?
    /// Nothing changes on screen for the first 0.3 seconds, so quick answers don't flicker.
    private(set) var showsPlaceholders = false

    var selection: Set<Row.ID> = [] { didSet { if selection != oldValue { PreviewPanel.shared.selectionChanged(in: self) } } }
    var sheet: Sheet?
    var showsInspector: Bool
    var showsLog: Bool

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    @ObservationIgnored private var isLoadingMore = false
    @ObservationIgnored private var nextToken: String?
    @ObservationIgnored private var allBuckets: [Row] = []

    init(app: AppModel) {
        self.app = app
        showsInspector = UserDefaults.standard.bool(forKey: Preference.opensInspector)
        showsLog = UserDefaults.standard.bool(forKey: Preference.opensLog)
    }

    var connection: S3Connection? { app.connection(connectionID) }
    var isLoading: Bool { if case .loading = phase { true } else { false } }
    var selectedRows: [Row] { isLoading ? [] : rows.filter { selection.contains($0.id) } }
    var selectedObjects: [S3Object] { selectedRows.compactMap(\.object) }
    var canGoUp: Bool { !prefix.isEmpty || (bucket != nil && connection?.bucket == nil) }

    // MARK: Moving around

    func open(_ id: S3Connection.ID?) {
        connectionID = id
        guard let connection else { return clear() }
        go(to: connection.bucket, prefix: "")
    }

    func go(to bucket: String?, prefix: String) {
        self.bucket = bucket
        self.prefix = prefix
        filterTask?.cancel()
        filter = ""
        filterTask?.cancel()
        load()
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
        if prefix.isEmpty { return go(to: nil, prefix: "") }
        let parent = prefix.dropLast().lastIndex(of: "/").map { String(prefix[...$0]) } ?? ""
        go(to: bucket, prefix: parent)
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
        task?.cancel()
        connectionID = nil
        bucket = nil
        prefix = ""
        filter = ""
        replaceRows([])
        endLoading(.idle)
    }

    // MARK: Listing

    func load() {
        task?.cancel()
        guard let connection else { return }
        phase = .loading
        loadingSince = .now
        moreProblem = nil
        isLoadingMore = false
        showsOnlyOpenedBuckets = false
        task = Task {
            let placeholders = Task {
                try await Task.sleep(for: .milliseconds(300))
                replaceRows([])
                showsPlaceholders = true
            }
            defer { placeholders.cancel() }
            do {
                let service = try app.service(connection)
                if let bucket {
                    let page = try await service.list(bucket: bucket, prefix: prefix + filter)
                    try Task.checkCancellation()
                    replaceRows(rows(of: page))
                    nextToken = page.next
                } else {
                    try await loadBuckets(service, connection)
                }
                hasMore = nextToken != nil
                endLoading(.loaded)
            } catch {
                // A newer listing has taken over.
                guard !Task.isCancelled else { return }
                replaceRows([])
                endLoading(.failed(error))
            }
        }
    }

    private func loadBuckets(_ service: S3Service, _ connection: S3Connection) async throws {
        let opened = connection.openedBuckets ?? []
        func row(_ name: String, _ created: Date? = nil) -> Row { Row(kind: .bucket, id: name, name: name, modified: created) }
        var found: [Row] = [], onlyOpened = false
        do {
            found = try await service.buckets().map { row($0.name, $0.created) }
        } catch let problem as S3Problem where problem.kind == .denied && !opened.isEmpty {
            onlyOpened = true
        }
        try Task.checkCancellation()
        // The key may also open buckets of other accounts, which are never listed.
        let names = Set(found.map(\.id))
        allBuckets = found + opened.filter { !names.contains($0) }.map { row($0) }
        nextToken = nil
        replaceRows(matchingBuckets)
        showsOnlyOpenedBuckets = onlyOpened
    }

    private var matchingBuckets: [Row] {
        filter.isEmpty ? allBuckets : allBuckets.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    private func rows(of page: S3Page) -> [Row] {
        func name(_ key: String) -> String { key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : key }
        return page.folders.map { Row(kind: .folder, id: $0, name: name($0)) }
            // Some tools store an empty object to stand for the folder itself.
            + page.objects.filter { $0.key != prefix }.map { Row(kind: .object($0), id: $0.key, name: name($0.key), modified: $0.modified) }
    }

    /// Called as the end of the list comes into view.
    func loadMore() {
        guard hasMore, !isLoadingMore, moreProblem == nil, case .loaded = phase, let connection, let bucket, let nextToken else { return }
        isLoadingMore = true
        task = Task {
            do {
                let page = try await app.service(connection).list(bucket: bucket, prefix: prefix + filter, after: nextToken)
                try Task.checkCancellation()
                rows += rows(of: page)
                self.nextToken = page.next
                hasMore = page.next != nil
            } catch {
                guard !Task.isCancelled else { return }
                moreProblem = error
            }
            isLoadingMore = false
        }
    }

    func retryMore() {
        moreProblem = nil
        loadMore()
    }

    func cancelLoading() {
        task?.cancel()
        replaceRows([])
        endLoading(.failed(CancellationError()))
    }

    private func filterChanged() {
        filterTask?.cancel()
        guard connection != nil else { return }
        if bucket == nil {
            if case .loaded = phase { replaceRows(matchingBuckets) }
            return
        }
        filterTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { load() }
        }
    }

    private func replaceRows(_ new: [Row]) {
        rows = new
        listing += 1
        nextToken = nil
        hasMore = false
        let kept = selection.intersection(new.map(\.id))
        if kept != selection { selection = kept }
    }

    private func endLoading(_ phase: Phase) {
        self.phase = phase
        loadingSince = nil
        showsPlaceholders = false
    }

    // MARK: Actions

    func accept(_ problem: CertificateProblem, always: Bool) {
        guard let connection else { return }
        do {
            try app.accept(problem, always: always, for: connection)
            load()
        } catch { phase = .failed(error) }
    }

    func openBucket(named name: String) {
        guard var connection else { return }
        if !(connection.openedBuckets ?? []).contains(name) {
            connection.openedBuckets = (connection.openedBuckets ?? []) + [name]
            do { try app.save(connection) } catch { return phase = .failed(error) }
        }
        go(to: name, prefix: "")
    }

    func forgetBucket(_ name: String) {
        guard var connection else { return }
        connection.openedBuckets?.removeAll { $0 == name }
        do { try app.save(connection) } catch { return phase = .failed(error) }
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
    static let opensInspector = "opensInspector", opensLog = "opensLog", previewLimit = "previewLimitMB"
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
