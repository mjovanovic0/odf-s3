import FileProvider
import S3Core
import UniformTypeIdentifiers

/// Where an item lives: the location itself, or a bucket and key in one connection.
/// Written as `connection/bucket/key`. Folder keys end in "/", and the bucket itself has an empty key.
struct ItemPath: Equatable {
    var connection: String
    var bucket: String
    var key: String

    init(connection: String, bucket: String, key: String) {
        self.connection = connection
        self.bucket = bucket
        self.key = key
    }

    init?(_ identifier: NSFileProviderItemIdentifier) {
        let parts = identifier.rawValue.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        self.init(connection: parts[0], bucket: parts[1], key: parts[2])
    }

    var identifier: NSFileProviderItemIdentifier { .init("\(connection)/\(bucket)/\(key)") }
    var isFolder: Bool { key.isEmpty || key.hasSuffix("/") }
    var name: String { key.isEmpty ? bucket : String(key.split(separator: "/").last ?? "") }

    var parent: NSFileProviderItemIdentifier {
        if key.isEmpty { return .rootContainer }
        let trimmed = key.hasSuffix("/") ? key.dropLast() : key[...]
        let folder = trimmed.lastIndex(of: "/").map { String(trimmed[...$0]) } ?? ""
        return ItemPath(connection: connection, bucket: bucket, key: folder).identifier
    }

    /// Finder can't show keys with empty or dot path segments, such as "a//b".
    var canBeShown: Bool {
        let trimmed = key.hasSuffix("/") ? key.dropLast() : key[...]
        return key.isEmpty || trimmed.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

final class FinderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion

    /// Read-only: nothing here allows writing, renaming, moving or deleting.
    var capabilities: NSFileProviderItemCapabilities {
        contentType == .folder ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading, .allowsEvicting]
    }

    private init(id: NSFileProviderItemIdentifier, parent: NSFileProviderItemIdentifier, name: String, type: UTType,
                 size: Int64? = nil, modified: Date? = nil, version: String = "folder") {
        itemIdentifier = id
        parentItemIdentifier = parent
        filename = name
        contentType = type
        documentSize = size.map(NSNumber.init(value:))
        contentModificationDate = modified
        itemVersion = NSFileProviderItemVersion(contentVersion: Data(version.utf8), metadataVersion: Data(version.utf8))
    }

    static func root(_ name: String) -> FinderItem {
        FinderItem(id: .rootContainer, parent: .rootContainer, name: name, type: .folder)
    }

    static func folder(_ path: ItemPath) -> FinderItem {
        FinderItem(id: path.identifier, parent: path.parent, name: path.name, type: .folder)
    }

    static func file(_ path: ItemPath, _ object: S3Object) -> FinderItem {
        let type = UTType(filenameExtension: (path.name as NSString).pathExtension) ?? .data
        // Listings and HEAD may quote the ETag differently.
        let etag = object.etag?.trimmingCharacters(in: ["\""]) ?? ""
        return FinderItem(id: path.identifier, parent: path.parent, name: path.name, type: type, size: object.size,
                          modified: object.modified, version: "\(etag)-\(object.size)")
    }
}
