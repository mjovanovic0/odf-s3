import FileProvider
import FinderCore
import UniformTypeIdentifiers

/// One folder or file, as File Provider wants it.
final class FinderItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let capabilities: NSFileProviderItemCapabilities
    /// Read by the rules in Info.plist that choose the menu items.
    let userInfo: [AnyHashable: Any]?

    /// Nothing downloads before the user opens it, also when it changed on the server.
    var contentPolicy: NSFileProviderContentPolicy { contentType == .folder ? .inherited : .downloadLazilyAndEvictOnRemoteUpdate }

    init(_ entry: Entry, store: String) {
        itemIdentifier = Identifier.make(entry.id, store)
        parentItemIdentifier = Identifier.make(entry.parent, store)
        filename = entry.shown
        contentType = entry.isFolder ? .folder : UTType(filenameExtension: (entry.shown as NSString).pathExtension) ?? .data
        documentSize = entry.isFolder ? nil : NSNumber(value: entry.size)
        contentModificationDate = entry.modified
        // Without "trashing", Finder deletes at once, because S3 has no Trash.
        let changes: NSFileProviderItemCapabilities = switch entry.kind {
        case .cluster, .connection: []
        case .bucket: .allowsAddingSubItems
        case .folder, .file: [.allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        }
        capabilities = changes.union(.allowsReading)
        let metadata = "\(entry.parent)/\(entry.shown)/\(entry.modified?.timeIntervalSince1970 ?? 0)"
        itemVersion = NSFileProviderItemVersion(contentVersion: Data(entry.version.utf8), metadataVersion: Data(Data(metadata.utf8).base64EncodedString().suffix(120).utf8))
        let isInBucket = entry.kind != .cluster && entry.kind != .connection
        userInfo = ["isFolder": entry.isFolder ? 1 : 0, "hasURI": isInBucket ? 1 : 0, "takesFiles": isInBucket && entry.isFolder ? 1 : 0]
    }

    init(root name: String) {
        itemIdentifier = .rootContainer
        parentItemIdentifier = .rootContainer
        filename = name
        contentType = .folder
        documentSize = nil
        contentModificationDate = nil
        capabilities = .allowsReading
        itemVersion = NSFileProviderItemVersion(contentVersion: Data("folder".utf8), metadataVersion: Data("root".utf8))
        userInfo = ["isFolder": 1, "hasURI": 0, "takesFiles": 0]
    }
}

/// "STORE/NUMBER". The first part differs for each database, so that an old number never means a new item.
enum Identifier {
    static func make(_ id: Int64, _ store: String) -> NSFileProviderItemIdentifier { id == 0 ? .rootContainer : .init("\(store)/\(id)") }

    static func number(_ identifier: NSFileProviderItemIdentifier, _ store: String) throws -> Int64 {
        if identifier == .rootContainer { return 0 }
        let parts = identifier.rawValue.split(separator: "/")
        guard parts.count == 2, parts[0] == store, let id = Int64(parts[1]) else { throw FinderProblem.noSuchItem }
        return id
    }
}
