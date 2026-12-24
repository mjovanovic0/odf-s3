import FileProvider
import Foundation
import os
import S3Core

/// Shows saved connections in Finder, read-only. Runs without the app and talks to S3 directly.
final class FinderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    static let log = Logger(subsystem: "net.jovanovich.odf-s3.finder", category: "finder")
    private let domain: NSFileProviderDomain
    private let source: Source

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        source = Source(cluster: domain.identifier.rawValue)
        super.init()
    }

    func invalidate() {}

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        if identifier == .rootContainer {
            completionHandler(FinderItem.root(domain.displayName), nil)
            return Progress()
        }
        let done = Unchecked(completionHandler)
        return run("item") { [source] in
            let item = try await source.item(identifier)
            done.value(item, nil)
        } failure: { done.value(nil, $0) }
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), domain = Unchecked(domain)
        return run("fetch") { [source] in
            guard let manager = NSFileProviderManager(for: domain.value) else { throw NSFileProviderError(.providerNotFound) }
            let file = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)
            do {
                let item = try await source.download(identifier, to: file)
                done.value(file, item, nil)
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        } failure: { done.value(nil, nil, $0) }
    }

    func enumerator(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        FinderEnumerator(identifier, source: source)
    }

    // Writing comes in milestone 4, behind its own switch.

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields, contents: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
        return Progress()
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents: URL?, options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, CocoaError(.fileWriteNoPermission))
        return Progress()
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        completionHandler(CocoaError(.fileWriteNoPermission))
        return Progress()
    }

    private func run(_ name: String, _ work: @escaping @Sendable () async throws -> Void,
                     failure: @escaping @Sendable (Error) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let task = Task {
            do {
                try await work()
                progress.completedUnitCount = 1
            } catch {
                Self.log.error("\(name, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
                failure(Source.finderError(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}

/// Completion handlers from the system may be called from any thread, which Swift can't tell.
struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// The saved connections of one location.
struct Source: Sendable {
    let cluster: String

    func connections() throws -> [S3Connection] {
        let group = Bundle.main.object(forInfoDictionaryKey: "KeychainGroup") as? String ?? ""
        return try ConnectionStore(accessGroup: group).all().filter { $0.cluster == cluster && $0.isInFinder }
    }

    func service(_ path: ItemPath) throws -> S3Service {
        guard let connection = try connections().first(where: { $0.id == path.connection }) else { throw NSFileProviderError(.noSuchItem) }
        return try S3Service(connection)
    }

    func item(_ identifier: NSFileProviderItemIdentifier) async throws -> FinderItem {
        guard let path = ItemPath(identifier) else { throw NSFileProviderError(.noSuchItem) }
        if path.isFolder { return .folder(path) }
        return .file(path, try await service(path).head(bucket: path.bucket, key: path.key))
    }

    func download(_ identifier: NSFileProviderItemIdentifier, to file: URL) async throws -> FinderItem {
        guard let path = ItemPath(identifier), !path.isFolder else { throw NSFileProviderError(.noSuchItem) }
        return .file(path, try await service(path).download(bucket: path.bucket, key: path.key, to: file))
    }

    func page(_ identifier: NSFileProviderItemIdentifier, after token: String?) async throws -> ([FinderItem], String?) {
        if identifier == .rootContainer {
            // Milestone 0 connections open one bucket each.
            let buckets = try connections().compactMap { connection in
                connection.bucket.map { ItemPath(connection: connection.id, bucket: $0, key: "") }
            }
            return (buckets.map(FinderItem.folder), nil)
        }
        guard let path = ItemPath(identifier), path.isFolder else { throw NSFileProviderError(.noSuchItem) }
        let page = try await service(path).list(bucket: path.bucket, prefix: path.key, after: token)
        func child(_ key: String) -> ItemPath { ItemPath(connection: path.connection, bucket: path.bucket, key: key) }
        let folders = page.folders.map(child).filter(\.canBeShown).map(FinderItem.folder)
        // Some tools store an empty object to stand for the folder itself.
        let files = page.objects.filter { !$0.key.hasSuffix("/") }.map { (child($0.key), $0) }
            .filter { $0.0.canBeShown }.map { FinderItem.file($0.0, $0.1) }
        return (folders + files, page.next)
    }

    static func finderError(_ error: Error) -> Error {
        switch error {
        case is NSFileProviderError, is CancellationError, is CocoaError: error
        case let problem as S3Problem where [.notFound, .noSuchBucket].contains(problem.kind): NSFileProviderError(.noSuchItem)
        case let problem as S3Problem where [.denied, .keysRejected].contains(problem.kind): NSFileProviderError(.notAuthenticated)
        default: NSFileProviderError(.serverUnreachable)
        }
    }
}

final class FinderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let identifier: NSFileProviderItemIdentifier
    private let source: Source

    init(_ identifier: NSFileProviderItemIdentifier, source: Source) {
        self.identifier = identifier
        self.source = source
    }

    func invalidate() {}

    // S3 has no change feed, so every check for changes ends in a fresh listing.

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data("listing".utf8)))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        if identifier == .workingSet || identifier == .trashContainer {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
        } else {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
        }
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if identifier == .workingSet || identifier == .trashContainer {
            observer.finishEnumerating(upTo: nil)
            return
        }
        let first = [NSFileProviderPage.initialPageSortedByName as Data, NSFileProviderPage.initialPageSortedByDate as Data]
        let token = first.contains(page.rawValue) ? nil : String(decoding: page.rawValue, as: UTF8.self)
        let observer = Unchecked(observer)
        Task { [source, identifier] in
            do {
                let (items, next) = try await source.page(identifier, after: token)
                observer.value.didEnumerate(items)
                observer.value.finishEnumerating(upTo: next.map { NSFileProviderPage(Data($0.utf8)) })
            } catch {
                FinderExtension.log.error("list failed: \(String(describing: type(of: error)), privacy: .public)")
                observer.value.finishEnumeratingWithError(Source.finderError(error))
            }
        }
    }
}
