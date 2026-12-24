import FileProvider
import FinderCore
import Foundation
import Synchronization

/// Lists one folder, or everything Finder knows, which the system calls the working set.
final class FinderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let folder: Int64?
    private let location: Location
    private let isWatching: Mutex<Bool>

    init(_ folder: Int64?, _ location: Location) {
        (self.folder, self.location) = (folder, location)
        isWatching = Mutex(folder != nil)
        super.init()
        if let folder { location.watch(folder) }
    }

    deinit { stop() }
    func invalidate() { stop() }

    private func stop() {
        let was = isWatching.withLock { value in defer { value = false }; return value }
        if was, let folder { location.unwatch(folder) }
    }

    private func anchor(_ change: Int64) -> NSFileProviderSyncAnchor { .init(Data("\(location.store)/\(change)".utf8)) }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler((try? location.sync.store.change()).map(anchor))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let parts = String(decoding: anchor.rawValue, as: UTF8.self).split(separator: "/"), observer = Unchecked(observer)
        guard parts.count == 2, parts[0] == location.store, let start = Int64(parts[1]) else {
            return observer.value.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
        }
        let limit = min(max(observer.value.suggestedBatchSize ?? 200, 50), 2000)
        Task { [self] in
            do {
                // Connections that were added, removed or switched in the app.
                if folder == nil || folder == 0 { _ = try await location.sync.refresh(0) }
                let found = try location.sync.store.changes(after: start, limit: limit)
                // Changes go first, so that one bucket with a problem does not hold up the others.
                let problem = folder == nil ? location.problem : nil
                if let problem, found.changes.isEmpty { return observer.value.finishEnumeratingWithError(problem) }
                defer { if problem != nil { location.signal() } }
                let changes = found.changes.filter { folder == nil || $0.entry == nil || $0.entry?.parent == folder }
                observer.value.didUpdate(changes.compactMap { $0.entry.map(location.item) })
                observer.value.didDeleteItems(withIdentifiers: changes.filter { $0.entry == nil }.map { Identifier.make($0.id, location.store) })
                observer.value.finishEnumeratingChanges(upTo: self.anchor(found.upTo), moreComing: !found.isComplete)
            } catch { observer.value.finishEnumeratingWithError(location.error(error, at: folder, isListing: true)) }
        }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let first = [NSFileProviderPage.initialPageSortedByName as Data, NSFileProviderPage.initialPageSortedByDate as Data]
        let page = first.contains(page.rawValue) ? nil : String(decoding: page.rawValue, as: UTF8.self), observer = Unchecked(observer)
        Task { [self] in
            do {
                let entries: [Entry], next: String?
                if let folder { (entries, next) = try await location.sync.page(folder, after: page) } else {
                    entries = try location.sync.store.all(after: page.flatMap(Int64.init) ?? 0, limit: 1000)
                    next = entries.count == 1000 ? "\(entries[999].id)" : nil
                }
                if let folder { location.note(folder, nil) }
                observer.value.didEnumerate(entries.map(location.item))
                observer.value.finishEnumerating(upTo: next.map { NSFileProviderPage(Data($0.utf8)) })
            } catch {
                // The rest of a listing is forgotten when the extension starts again.
                if page != nil, case FinderProblem.noSuchItem = error { return observer.value.finishEnumeratingWithError(NSFileProviderError(.pageExpired)) }
                let error = location.error(error, at: folder, isListing: true)
                if let folder { location.note(folder, error) }
                FinderExtension.log.error("list failed: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
                observer.value.finishEnumeratingWithError(error)
            }
        }
    }
}
