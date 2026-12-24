import CryptoKit
import Foundation
import S3Core

public enum FinderProblem: Error {
    case noSuchItem
    /// Another item has this name already.
    case collision(Entry)
    /// The item stays, because it is not what the user saw, or because the server refused.
    case kept(Entry)
    case notEmpty
    case readOnly
    /// A folder with more objects than Finder may change at once.
    case tooLarge
    /// Belongs to this Mac only.
    case excluded
}

/// Where an entry is stored. `key` ends in "/" for a folder, and is empty for the bucket itself.
public struct Place: Sendable, Equatable {
    public var connection: String
    public var bucket: String?
    public var key: String
}

/// The location in Finder: lists folders, finds changes, and carries out what the user does.
public actor FinderSync {
    /// Renaming a folder copies and deletes everything in it, and Finder doesn't ask first.
    public static let folderLimit = 1000

    public nonisolated let store: FinderStore
    private let connections: @Sendable () throws -> [S3Connection]
    private var services: [String: (connection: S3Connection, service: S3Service)] = [:]
    private var pages: [String: (token: String, seen: Set<Int64>, stamp: Int)] = [:]
    /// Counts changes made here for each folder. A listing that ran at the same time can miss them.
    private var stamps: [Int64: Int] = [:]
    private var busy: [Int64: Int] = [:]

    public init(store: FinderStore, connections: @escaping @Sendable () throws -> [S3Connection]) {
        self.store = store
        self.connections = connections
    }

    // MARK: Places

    public nonisolated func entry(_ id: Int64) throws -> Entry {
        guard let entry = try store.entry(id) else { throw FinderProblem.noSuchItem }
        return entry
    }

    public nonisolated func place(_ id: Int64) throws -> Place {
        let path = try store.path(id)
        guard let last = path.last else { throw FinderProblem.noSuchItem }
        let bucket = path.first { $0.kind == .bucket }?.name
        let names = path.filter { $0.kind == .folder || $0.kind == .file }.map { $0.name + ($0.isFolder ? "/" : "") }
        return Place(connection: last.connection, bucket: bucket, key: names.joined())
    }

    private func service(_ id: String) throws -> S3Service {
        guard let connection = try connections().first(where: { $0.id == id }) else { throw FinderProblem.noSuchItem }
        if let known = services[id], known.connection == connection { return known.service }
        // Uses only certificates that the user always trusts, because nobody can be asked here.
        let service = try S3Service(connection)
        services[id] = (connection, service)
        return service
    }

    private func bucketPlace(_ id: Int64) throws -> (service: S3Service, bucket: String, key: String) {
        let place = try place(id)
        guard let bucket = place.bucket else { throw FinderProblem.readOnly }
        return (try service(place.connection), bucket, place.key)
    }

    // MARK: Listing

    /// One page of a folder. Pass 0 for the location itself.
    public func page(_ folder: Int64, after page: String? = nil) async throws -> (entries: [Entry], next: String?) {
        var seen: Set<Int64> = [], token: String?, stamp = self.stamp(folder)
        if let page {
            guard let known = pages.removeValue(forKey: page) else { throw FinderProblem.noSuchItem }
            (token, seen, stamp) = (known.token, known.seen, known.stamp)
        }
        let (found, next) = try await list(folder, after: token)
        let entries = try store.add(found, to: folder)
        seen.formUnion(entries.map(\.id))
        if let next {
            let id = UUID().uuidString
            pages[id] = (next, seen, stamp)
            return (entries, id)
        }
        if stamp >= 0, stamp == self.stamp(folder) { try store.keep(only: seen, in: folder) }
        return (entries, nil)
    }

    /// Reads a folder again. True when Finder must be told about changes.
    public func refresh(_ folder: Int64) async throws -> Bool {
        let before = try store.change(), stamp = stamp(folder)
        var all: [Found] = [], token: String?
        repeat {
            let (found, next) = try await list(folder, after: token)
            all += found
            token = next
            try Task.checkCancellation()
        } while token != nil
        // The user changed something here meanwhile. The next check sees it.
        guard stamp >= 0, stamp == self.stamp(folder) else { return false }
        let ids = Set(try store.add(all, to: folder).map(\.id))
        try store.keep(only: ids, in: folder)
        // What the user added or removed in the app can be in any cluster. This needs no server.
        if folder == 0 { for cluster in try store.children(0) { _ = try await refresh(cluster.id) } }
        return try store.change() != before
    }

    /// -1 while a change is on its way.
    private func stamp(_ folder: Int64) -> Int { busy[folder] == nil ? stamps[folder] ?? 0 : -1 }

    private func changing<T: Sendable>(_ folders: Set<Int64>, _ body: () async throws -> T) async throws -> T {
        for folder in folders { busy[folder, default: 0] += 1 }
        defer {
            for folder in folders {
                stamps[folder, default: 0] += 1
                busy[folder] = busy[folder] == 1 ? nil : busy[folder]! - 1
            }
        }
        return try await body()
    }

    private func list(_ folder: Int64, after token: String?) async throws -> ([Found], String?) {
        if folder == 0 { return (try clusters(), nil) }
        let entry = try entry(folder)
        if entry.kind == .cluster { return (try buckets(of: entry.name), nil) }
        let place = try place(folder), service = try service(entry.connection)
        func found(_ kind: Entry.Kind, _ name: String) -> Found { Found(kind: kind, name: name, connection: entry.connection) }
        guard let bucket = place.bucket else {
            let opened = try connections().first { $0.id == entry.connection }?.openedBuckets ?? []
            var names: [String] = []
            do { names = try await service.buckets().map(\.name) } catch let problem as S3Problem where problem.kind == .denied && !opened.isEmpty {}
            return ((names + opened.filter { !names.contains($0) }).map { found(.bucket, $0) }, nil)
        }
        let page = try await service.list(bucket: bucket, prefix: place.key, after: token)
        let folders = page.folders.compactMap { key in Self.name(key.dropLast(), in: place.key).map { found(.folder, $0) } }
        let files = page.objects.compactMap { object in
            Self.name(object.key[...], in: place.key).map { name in
                var file = found(.file, name)
                (file.size, file.modified, file.etag) = (object.size, object.modified, Entry.clean(object.etag))
                return file
            }
        }
        return (folders + files, page.next)
    }

    /// The app never gives a cluster this name.
    private static let other = "Other"

    /// The first level: clusters, and one folder for connections added by hand.
    private func clusters() throws -> [Found] {
        Set(try connections().map { $0.cluster ?? Self.other }).sorted().map {
            Found(kind: .cluster, name: $0, shown: $0.replacingOccurrences(of: "/", with: "-"), connection: "")
        }
    }

    /// The second level: buckets of connections that open one, and a folder for each connection that opens several.
    private func buckets(of cluster: String) throws -> [Found] {
        let all = try connections().filter { ($0.cluster ?? Self.other) == cluster }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let buckets = Dictionary(grouping: all.compactMap(\.bucket)) { $0 }
        return all.map { connection in
            // Two connections can open the same bucket with different keys, and servers added by hand can use the same names.
            let isTwin = (buckets[connection.bucket ?? ""]?.count ?? 0) > 1 && connection.name != connection.bucket
            let shown = (connection.bucket.map { isTwin ? "\($0) (\(connection.name))" : $0 } ?? connection.name).replacingOccurrences(of: "/", with: "-")
            return Found(kind: connection.bucket == nil ? .connection : .bucket, name: connection.bucket ?? connection.id, shown: shown, connection: connection.id,
                         etag: connection.endpoint.absoluteString)
        }
    }

    /// The last part of a key, or nil when Finder can't show it.
    static func name(_ key: Substring, in prefix: String) -> String? {
        guard key.hasPrefix(prefix) else { return nil }
        let name = String(key.dropFirst(prefix.count))
        return ["", ".", "..", ".DS_Store"].contains(name) || name.contains("/") || name.contains("\0") || name.utf8.count > 255 ? nil : name
    }

    // MARK: Files

    /// Downloads the bytes as they are stored, and returns what was downloaded.
    public func fetch(_ id: Int64, to file: URL, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> Entry {
        let entry = try entry(id), place = try bucketPlace(id)
        guard !entry.isFolder else { throw FinderProblem.noSuchItem }
        let object: S3Object
        do {
            object = try await place.service.download(bucket: place.bucket, key: place.key, to: file) { progress($0, entry.size) }
        } catch let problem as S3Problem where problem.kind == .notFound {
            try store.remove(id)
            throw FinderProblem.noSuchItem
        }
        return try record(object, as: entry.name, in: entry.parent, connection: entry.connection)
    }

    private func record(_ object: S3Object, as name: String, in parent: Int64, connection: String) throws -> Entry {
        try store.add([file(object, name, connection)], to: parent)[0]
    }

    private func file(_ object: S3Object, _ name: String, _ connection: String) -> Found {
        Found(kind: .file, name: name, connection: connection, size: object.size, modified: object.modified, etag: Entry.clean(object.etag))
    }

    /// The folder for a new or moved item. Nothing can be added beside buckets.
    private func writable(_ folder: Int64) throws -> (entry: Entry, service: S3Service, bucket: String, key: String) {
        guard folder != 0 else { throw FinderProblem.readOnly }
        let entry = try entry(folder)
        guard entry.kind == .bucket || entry.kind == .folder else { throw FinderProblem.readOnly }
        let place = try bucketPlace(folder)
        return (entry, place.service, place.bucket, place.key)
    }

    // MARK: Changes from Finder

    /// Stores a new file or folder. Never replaces an object.
    /// - Parameter mayExist: the system is matching what it has with the server. Returns nil when there is nothing to match and nothing to store.
    public func create(_ name: String, in parent: Int64, isFolder: Bool, file: URL?, mayExist: Bool = false,
                       progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> Entry? {
        if name == ".DS_Store" { throw FinderProblem.excluded }
        // Other computers would not find a key with the split form of "č".
        let name = name.precomposedStringWithCanonicalMapping, folder = try writable(parent), key = folder.key + name
        let (service, bucket, connection) = (folder.service, folder.bucket, folder.entry.connection)
        return try await changing([parent]) {
            if isFolder {
                if try await !holdsObjects(service, bucket, key + "/") { try await service.putEmpty(bucket: bucket, key: key + "/") }
                return try store.add([Found(kind: .folder, name: name, connection: connection)], to: parent)[0]
            }
            if let object = try await service.existing(bucket: bucket, key: key) {
                let entry = try record(object, as: name, in: parent, connection: connection)
                // An upload can succeed without the system hearing of it. It then tries again.
                if try file.map({ try Self.isSame($0, object) }) ?? mayExist { return entry }
                throw FinderProblem.collision(entry)
            }
            guard let file else {
                if mayExist { return nil }
                try await service.putEmpty(bucket: bucket, key: key)
                return try await stored(service, bucket, key, name, parent, connection)
            }
            try await service.upload(file, bucket: bucket, key: key, contentType: ContentType.of(name), progress: progress)
            return try await stored(service, bucket, key, name, parent, connection)
        }
    }

    private func stored(_ service: S3Service, _ bucket: String, _ key: String, _ name: String, _ parent: Int64, _ connection: String) async throws -> Entry {
        try record(try await service.head(bucket: bucket, key: key), as: name, in: parent, connection: connection)
    }

    /// Stores new contents, a new name or a new folder for an item.
    /// - Parameter base: the version the user started from.
    /// - Returns: `fetch` is true when the server's contents differ from the user's file, which is then stored beside it.
    public func modify(_ id: Int64, base: String?, name newName: String?, parent newParent: Int64?, contents: URL?,
                       progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (entry: Entry, fetch: Bool) {
        let old = try entry(id), place = try bucketPlace(id), parent = newParent ?? old.parent
        guard old.kind == .file || old.kind == .folder else { throw FinderProblem.readOnly }
        let source = try writable(old.parent), target = try writable(parent)
        // A name that Finder shows differently from the key is no new name.
        let name = newName == nil || newName == old.shown ? old.name : newName!.precomposedStringWithCanonicalMapping
        let key = target.key + name + (old.isFolder ? "/" : ""), connection = target.entry.connection
        let isMoved = key != place.key || target.bucket != place.bucket || connection != old.connection
        guard isMoved || contents != nil else { return (old, false) }

        return try await changing([old.parent, parent]) {
            if old.isFolder {
                if try await holdsObjects(target.service, target.bucket, key) {
                    throw FinderProblem.collision(try store.add([Found(kind: .folder, name: name, connection: connection)], to: parent)[0])
                }
                try await moveFolder((source.service, place.bucket, place.key), (target.service, target.bucket, key), isSameServer: connection == old.connection, progress: progress)
                return (try store.update(id, parent: parent, Found(kind: .folder, name: name, connection: connection)), false)
            }

            guard let current = try await source.service.existing(bucket: place.bucket, key: place.key) else {
                try store.remove(id)
                throw FinderProblem.noSuchItem
            }
            if isMoved, let object = try await target.service.existing(bucket: target.bucket, key: key) {
                throw FinderProblem.collision(try record(object, as: name, in: parent, connection: connection))
            }
            if let contents {
                if Entry.version(etag: current.etag, size: current.size) != base, try !Self.isSame(contents, current) {
                    // Someone else changed the object. Both versions are kept.
                    try await storeConflict(contents, beside: old, source, progress: progress)
                    return (try record(current, as: old.name, in: old.parent, connection: old.connection), true)
                }
                let tags = try await source.service.tags(bucket: place.bucket, key: place.key)
                try await target.service.upload(contents, bucket: target.bucket, key: key, contentType: isMoved ? ContentType.of(name) ?? current.contentType : current.contentType ?? ContentType.of(name),
                                                contentEncoding: current.contentEncoding, metadata: current.metadata, progress: progress)
                if !tags.isEmpty { try await target.service.setTags(tags, bucket: target.bucket, key: key) }
                if isMoved { try await source.service.delete(bucket: place.bucket, key: place.key) }
            } else {
                try await copy(current, (source.service, place.bucket, place.key), (target.service, target.bucket, key), isSameServer: connection == old.connection)
                do { try await source.service.delete(bucket: place.bucket, key: place.key) } catch {
                    // Without this, a refused rename would leave two objects.
                    await Self.undo(target.service, target.bucket, [key])
                    throw error
                }
            }
            let object = try await target.service.head(bucket: target.bucket, key: key)
            return (try store.update(id, parent: parent, file(object, name, connection)), false)
        }
    }

    /// Deletes one object, or a folder. Throws `kept` when the server has a version the user did not see.
    public func delete(_ id: Int64, base: String?, isRecursive: Bool) async throws {
        guard let entry = try store.entry(id) else { return }
        guard entry.kind == .file || entry.kind == .folder else { throw FinderProblem.kept(entry) }
        let place = try bucketPlace(id)
        do { _ = try writable(entry.parent) } catch FinderProblem.readOnly { throw FinderProblem.kept(entry) }
        try await changing([entry.parent, id]) {
            if entry.isFolder {
                let keys = try await objects(place.service, place.bucket, place.key, limit: isRecursive ? Self.folderLimit : 1, orElse: isRecursive ? .kept(entry) : .notEmpty)
                if !isRecursive, keys.contains(where: { $0 != place.key }) { throw FinderProblem.notEmpty }
                if !keys.isEmpty {
                    let failures = try await place.service.delete(bucket: place.bucket, keys: keys)
                    if !failures.isEmpty { throw FinderProblem.kept(entry) }
                }
            } else if let object = try await place.service.existing(bucket: place.bucket, key: place.key) {
                guard Entry.version(etag: object.etag, size: object.size) == base else { throw FinderProblem.kept(try record(object, as: entry.name, in: entry.parent, connection: entry.connection)) }
                do { try await place.service.delete(bucket: place.bucket, key: place.key) } catch let problem as S3Problem where problem.kind == .denied { throw FinderProblem.kept(entry) }
            }
            try store.remove(id)
        }
    }

    // MARK: Helpers

    private typealias Spot = (service: S3Service, bucket: String, key: String)

    private func holdsObjects(_ service: S3Service, _ bucket: String, _ prefix: String) async throws -> Bool {
        let page = try await service.list(bucket: bucket, prefix: prefix, limit: 1)
        return !page.objects.isEmpty || !page.folders.isEmpty || page.next != nil
    }

    /// The keys in a folder. Stops as soon as there are more than `limit`.
    private func objects(_ service: S3Service, _ bucket: String, _ prefix: String, limit: Int, orElse problem: FinderProblem) async throws -> [String] {
        precondition(prefix.hasSuffix("/"), "An empty prefix is the whole bucket.")
        let keys = Collected<String>()
        try await service.listAll(bucket: bucket, prefix: prefix) { page in
            if await keys.add(page.map(\.key)) > limit { throw problem }
        }
        return await keys.items
    }

    private func copy(_ object: S3Object, _ from: Spot, _ to: Spot, isSameServer: Bool) async throws {
        if isSameServer, object.size <= S3Service.copyLimit {
            try await from.service.copy(bucket: from.bucket, key: from.key, toBucket: to.bucket, toKey: to.key)
        } else {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let read = try await from.service.download(bucket: from.bucket, key: from.key, to: file), tags = try await from.service.tags(bucket: from.bucket, key: from.key)
            try await to.service.upload(file, bucket: to.bucket, key: to.key, contentType: read.contentType, contentEncoding: read.contentEncoding, metadata: read.metadata)
            if !tags.isEmpty { try await to.service.setTags(tags, bucket: to.bucket, key: to.key) }
        }
        // The original is deleted next, so make sure that the copy is there.
        guard try await to.service.existing(bucket: to.bucket, key: to.key)?.size == object.size else { throw URLError(.cannotCreateFile) }
    }

    /// Copies everything first, then deletes the originals. When a copy fails, the copies are removed and nothing has changed.
    private func moveFolder(_ from: Spot, _ to: Spot, isSameServer: Bool, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let keys = try await objects(from.service, from.bucket, from.key, limit: Self.folderLimit, orElse: .tooLarge), done = Collected<String>()
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, key) in keys.enumerated() {
                    if index >= 8 { try await group.next() }
                    let target = to.key + key.dropFirst(from.key.count)
                    group.addTask {
                        let object = try await from.service.head(bucket: from.bucket, key: key)
                        _ = await done.add([target])
                        try await self.copy(object, (from.service, from.bucket, key), (to.service, to.bucket, target), isSameServer: isSameServer)
                        progress(Int64(await done.items.count))
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            await Self.undo(to.service, to.bucket, await done.items)
            throw error
        }
        let failures = try await from.service.delete(bucket: from.bucket, keys: keys)
        if failures.count == keys.count, let first = failures.first {
            await Self.undo(to.service, to.bucket, await done.items)
            throw first.error
        }
    }

    /// Removes objects that this change made. Also runs when the change was cancelled.
    private static func undo(_ service: S3Service, _ bucket: String, _ keys: [String]) async {
        await Task.detached { for start in stride(from: 0, to: keys.count, by: S3Service.deleteLimit) { _ = try? await service.delete(bucket: bucket, keys: Array(keys[start..<min(start + S3Service.deleteLimit, keys.count)])) } }.value
    }

    private func storeConflict(_ file: URL, beside old: Entry, _ folder: (entry: Entry, service: S3Service, bucket: String, key: String),
                               progress: @escaping @Sendable (Int64) -> Void) async throws {
        let base = (old.name as NSString).deletingPathExtension, ending = (old.name as NSString).pathExtension
        for number in 1... {
            let name = "\(base) (conflict\(number == 1 ? "" : " \(number)"))" + (ending.isEmpty ? "" : ".\(ending)")
            if let object = try await folder.service.existing(bucket: folder.bucket, key: folder.key + name) {
                // From an earlier try that the system did not hear of.
                if try Self.isSame(file, object) { return }
                continue
            }
            try await folder.service.upload(file, bucket: folder.bucket, key: folder.key + name, contentType: ContentType.of(name), progress: progress)
            _ = try await stored(folder.service, folder.bucket, folder.key + name, name, old.parent, old.connection)
            return
        }
    }

    /// Compares by size and ETag, which is an MD5 of the contents, or of the MD5s of its parts. An unknown kind of ETag counts as different.
    static func isSame(_ file: URL, _ object: S3Object) throws -> Bool {
        guard (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value == object.size else { return false }
        let handle = try FileHandle(forReadingFrom: file), part = S3Service.partSize(for: object.size)
        defer { try? handle.close() }
        func hex(_ digest: Insecure.MD5Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
        var whole = Insecure.MD5(), parts = Insecure.MD5(), count = 0
        while let data = try handle.read(upToCount: part), !data.isEmpty {
            whole.update(data: data)
            parts.update(data: Data(Insecure.MD5.hash(data: data)))
            count += 1
        }
        return [hex(whole.finalize()), "\(hex(parts.finalize()))-\(count)"].contains(Entry.clean(object.etag).lowercased())
    }
}

private actor Collected<Item: Sendable> {
    private(set) var items: [Item] = []
    func add(_ new: [Item]) -> Int {
        items += new
        return items.count
    }
}
