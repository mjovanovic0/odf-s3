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

/// The contents of one bucket or folder, or the list of buckets, loaded page by page.
@MainActor @Observable
final class Listing: Identifiable {
    enum Phase { case idle, loading, loaded, failed(any Error) }

    private(set) var connectionID: S3Connection.ID?
    /// Nil for the list of buckets.
    private(set) var bucket: String?
    /// The folder, ending in "/", or empty.
    private(set) var prefix = ""
    var filter = "" { didSet { if filter != oldValue { filterChanged() } } }

    private(set) var rows: [Row] = []
    /// Changes when the rows are replaced, and stays when more are added at the end.
    private(set) var version = 0
    /// The last change of `version` was a refresh of the same place, so the view must not scroll to the top.
    private(set) var keepsPosition = false
    private(set) var phase = Phase.idle
    private(set) var hasMore = false
    private(set) var moreProblem: (any Error)?
    /// Set when the keys can't list buckets, and the list holds only the ones opened by name.
    private(set) var showsOnlyOpenedBuckets = false
    private(set) var loadingSince: Date?
    /// Nothing changes on screen for the first 0.3 seconds, so quick answers don't flicker.
    private(set) var showsPlaceholders = false

    var selection: Set<Row.ID> = [] { didSet { if selection != oldValue { onSelection() } } }
    /// Left of the open folder in Columns. Its selection is that folder, also while the rows aren't there.
    var isAncestor = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored var onSelection: @MainActor () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var filterTask: Task<Void, Never>?
    @ObservationIgnored private var isLoadingMore = false
    @ObservationIgnored private var nextToken: String?
    @ObservationIgnored private var allBuckets: [Row] = []

    init(app: AppModel) { self.app = app }

    private var connection: S3Connection? { app.connection(connectionID) }
    var isLoading: Bool { if case .loading = phase { true } else { false } }

    func isAt(_ connectionID: S3Connection.ID?, _ bucket: String?, _ prefix: String) -> Bool {
        self.connectionID == connectionID && self.bucket == bucket && self.prefix == prefix
    }

    /// Shows another place. The old rows stay until the new ones arrive.
    func move(to connectionID: S3Connection.ID?, _ bucket: String?, _ prefix: String, delay: Duration = .zero) {
        self.connectionID = connectionID
        self.bucket = bucket
        self.prefix = prefix
        filter = ""
        filterTask?.cancel()
        load(delay: delay)
    }

    func stop() {
        task?.cancel()
        filterTask?.cancel()
    }

    func clear() {
        connectionID = nil
        bucket = nil
        prefix = ""
        filter = ""
        stop()
        replaceRows([])
        endLoading(.idle)
    }

    func fail(_ error: any Error) { phase = .failed(error) }

    /// - Parameter delay: lets quick key presses pass over folders without asking the server for each.
    func load(delay: Duration = .zero) {
        task?.cancel()
        guard let connection else { return }
        phase = .loading
        loadingSince = .now
        moreProblem = nil
        isLoadingMore = false
        showsOnlyOpenedBuckets = false
        task = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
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

    /// Reads as many rows again as there are now. The old rows stay until then.
    func refresh() {
        guard case .loaded = phase, let connection, let bucket else { return load() }
        task?.cancel()
        isLoadingMore = false
        let wanted = rows.count, prefix = prefix, filter = filter
        task = Task {
            do {
                let service = try app.service(connection)
                var found: [Row] = [], token: String?
                repeat {
                    let page = try await service.list(bucket: bucket, prefix: prefix + filter, after: token)
                    found += rows(of: page)
                    token = page.next
                } while token != nil && found.count < wanted
                try Task.checkCancellation()
                replaceRows(found, keepsPosition: true)
                nextToken = token
                hasMore = token != nil
                moreProblem = nil
            } catch {
                guard !Task.isCancelled else { return }
                moreProblem = error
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

    private func replaceRows(_ new: [Row], keepsPosition: Bool = false) {
        rows = new
        self.keepsPosition = keepsPosition
        version += 1
        nextToken = nil
        hasMore = false
        if isAncestor { return }
        let kept = selection.intersection(new.map(\.id))
        if kept != selection { selection = kept }
    }

    private func endLoading(_ phase: Phase) {
        self.phase = phase
        loadingSince = nil
        showsPlaceholders = false
    }
}
