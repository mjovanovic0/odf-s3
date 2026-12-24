import AppKit
import FileProvider
import FinderCore
import os
import S3Core

/// Shows saved connections in Finder. Runs without the app and talks to S3 directly.
final class FinderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction, @unchecked Sendable {
    static let log = Logger(subsystem: "net.jovanovich.odf-s3.finder", category: "finder")
    private let domain: NSFileProviderDomain
    private var name: String { domain.identifier.rawValue }

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() { Location.forget(name) }

    // MARK: Reading

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        if identifier == .rootContainer {
            completionHandler(FinderItem(root: domain.displayName), nil)
            return Progress()
        }
        let done = Unchecked(completionHandler)
        return run("item", identifier) { location, id, _ in
            // Finder asks about what it was told before. Changes come through the working set.
            let entry = try location.sync.entry(id)
            done.value(location.item(entry), nil)
        } failure: { done.value(nil, $0) }
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), domain = Unchecked(domain)
        return run("fetch", identifier) { location, id, progress in
            guard let manager = NSFileProviderManager(for: domain.value) else { throw NSFileProviderError(.providerNotFound) }
            let file = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)
            do {
                let entry = try await location.sync.fetch(id, to: file) { received, total in
                    progress.totalUnitCount = max(total, received, 1)
                    progress.completedUnitCount = received
                }
                done.value(file, location.item(entry), nil)
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        } failure: { done.value(nil, nil, $0) }
    }

    func enumerator(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if identifier == .trashContainer { throw CocoaError(.featureUnsupported) }
        let location = try Location.at(name)
        if identifier == .workingSet { return FinderEnumerator(nil, location) }
        do { return FinderEnumerator(try location.number(identifier), location) } catch { throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier) }
    }

    // MARK: Changing

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields, contents: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), type = template.contentType ?? .data, name = template.filename
        let isFolder = type.conforms(to: .directory), size = template.documentSize??.int64Value ?? 0
        return run("create", template.parentItemIdentifier, isChange: true) { location, parent, progress in
            // S3 can't store a link, and what it points to can be anywhere.
            if type.conforms(to: .symbolicLink) { throw FinderProblem.excluded }
            progress.totalUnitCount = max(size, 1)
            let entry = try await location.sync.create(name, in: parent, isFolder: isFolder, file: isFolder ? nil : contents, mayExist: options.contains(.mayAlreadyExist)) {
                progress.completedUnitCount = $0
            }
            done.value(entry.map(location.item), [], false, nil)
        } failure: { done.value(nil, [], false, $0) }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents: URL?, options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), size = item.documentSize??.int64Value ?? 0
        let name = changedFields.contains(.filename) ? item.filename : nil, parent = changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier : nil
        let base = String(data: baseVersion.contentVersion, encoding: .utf8), contents = changedFields.contains(.contents) ? contents : nil
        return run("modify", item.itemIdentifier, isChange: true) { location, id, progress in
            // Tags, dates and the like belong to this Mac. S3 has no place for them.
            guard name != nil || parent != nil || contents != nil else { return done.value(location.item(try location.sync.entry(id)), [], false, nil) }
            progress.totalUnitCount = max(size, 1)
            let result = try await location.sync.modify(id, base: base, name: name, parent: try parent.map(location.number), contents: contents) { progress.completedUnitCount = $0 }
            done.value(location.item(result.entry), [], result.fetch, nil)
            // The user's version is a new item then.
            if result.fetch { location.signal() }
        } failure: { done.value(nil, [], false, $0) }
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), base = String(data: baseVersion.contentVersion, encoding: .utf8)
        return run("delete", identifier, isChange: true) { location, id, _ in
            try await location.sync.delete(id, base: base, isRecursive: options.contains(.recursive))
            done.value(nil)
        } failure: { error in
            // What isn't there any more needs no delete.
            done.value((error as NSError).code == NSFileProviderError.noSuchItem.rawValue ? nil : error)
        }
    }

    // MARK: Menu

    func performAction(identifier: NSFileProviderExtensionActionIdentifier, onItemsWithIdentifiers items: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        let done = Unchecked(completionHandler)
        return run("action", items.first ?? .rootContainer) { location, id, _ in
            switch identifier.rawValue {
            case "net.jovanovich.odf-s3.show": NSWorkspace.shared.open(location.link(id))
            case "net.jovanovich.odf-s3.copy-uri":
                let places = try items.map { try location.sync.place(location.number($0)) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(places.compactMap { place in place.bucket.map { "s3://\($0)/\(place.key)" } }.joined(separator: "\n"), forType: .string)
            case "net.jovanovich.odf-s3.refresh": try await location.refresh(id)
            default: break
            }
            done.value(nil)
        } failure: { done.value($0) }
    }

    // MARK: Running

    private func run(_ what: String, _ identifier: NSFileProviderItemIdentifier, isChange: Bool = false,
                     _ work: @escaping @Sendable (Location, Int64, Progress) async throws -> Void, failure: @escaping @Sendable (Error) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1), name = name
        let task = Task {
            var id: Int64?
            do {
                let location = try Location.at(name)
                do {
                    let number = try location.number(identifier)
                    id = number
                    try await work(location, number, progress)
                    progress.completedUnitCount = progress.totalUnitCount
                } catch { throw location.error(error, at: id, isChange: isChange) }
            } catch {
                // Names and keys stay out of the system log.
                let error = error as NSError
                Self.log.error("\(what, privacy: .public) failed: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
                failure(error.domain == NSCocoaErrorDomain || error.domain == NSFileProviderErrorDomain ? error : NSFileProviderError(.serverUnreachable))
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
