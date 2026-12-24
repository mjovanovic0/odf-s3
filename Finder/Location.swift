import FileProvider
import FinderCore
import Foundation
import S3Core
import Synchronization

/// What all parts of the extension share for one location: the database, the S3 calls, and the folders that are open in Finder.
final class Location: Sendable {
    let domain: String
    let sync: FinderSync
    private let watched = Mutex<[Int64: (count: Int, task: Task<Void, Never>)]>([:])
    /// Folders that need a decision in the app, such as new keys. Finder shows a button only for a location, not for a folder in it.
    private let blocked = Mutex<[Int64: String]>([:])
    private static let all = Mutex<[String: Location]>([:])

    /// The system can create a new extension object before it drops the old one. Both must see each other's changes.
    static func at(_ domain: String) throws -> Location {
        try all.withLock { all in
            if let known = all[domain] { return known }
            let location = try Location(domain)
            all[domain] = location
            return location
        }
    }

    static func forget(_ domain: String) { all.withLock { $0[domain] = nil } }

    private init(_ domain: String) throws {
        self.domain = domain
        let file = try FinderFiles.database(domain), group = Bundle.main.object(forInfoDictionaryKey: "KeychainGroup") as? String ?? ""
        sync = FinderSync(store: try FinderStore(file)) { try ConnectionStore(accessGroup: group).all().filter { $0.finderLocation == domain } }
    }

    var store: String { sync.store.id }
    func item(_ entry: Entry) -> FinderItem { FinderItem(entry, store: store) }
    func number(_ identifier: NSFileProviderItemIdentifier) throws -> Int64 { try Identifier.number(identifier, store) }

    func signal() {
        let domain = NSFileProviderDomain(identifier: .init(domain), displayName: "")
        NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
    }

    /// Reads a folder again, and tells Finder when something changed.
    func refresh(_ folder: Int64) async throws {
        do {
            let isChanged = try await sync.refresh(folder)
            note(folder, nil)
            if isChanged { signal() }
        } catch {
            note(folder, self.error(error, at: folder, isListing: true))
            throw error
        }
    }

    /// Remembers whether a folder could be read, and tells the system when that changed.
    func note(_ folder: Int64, _ error: NSError?) {
        guard folder != 0 else { return }
        let isBlocked = error?.domain == NSFileProviderErrorDomain && error?.code == NSFileProviderError.notAuthenticated.rawValue
        // Other errors, such as a lost network, say nothing about the keys.
        if error != nil, !isBlocked { return }
        let link = isBlocked ? error?.userInfo[AppLink.key] as? String : nil
        let changed = blocked.withLock { blocked in defer { blocked[folder] = link }; return blocked[folder] != link }
        guard changed else { return }
        if link == nil, problem == nil, let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: .init(domain), displayName: "")) {
            manager.signalErrorResolved(NSFileProviderError(.notAuthenticated)) { _ in }
        }
        signal()
    }

    /// The error for the whole location, if a folder that is still there has one.
    var problem: NSError? {
        let link = blocked.withLock { blocked in
            for id in blocked.keys where (try? sync.entry(id)) == nil { blocked[id] = nil }
            return blocked.min { $0.key < $1.key }?.value
        }
        return link.map { NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue, userInfo: [AppLink.key: $0]) }
    }

    // MARK: Open folders

    /// S3 doesn't say when something changes, so a folder is read again for as long as Finder shows it.
    func watch(_ folder: Int64) {
        watched.withLock { watched in
            if let known = watched[folder] { return watched[folder] = (known.count + 1, known.task) }
            watched[folder] = (1, Task { [weak self] in
                var pause = Duration.seconds(2)
                while !Task.isCancelled {
                    try? await Task.sleep(for: pause)
                    guard !Task.isCancelled, let self else { return }
                    let start = ContinuousClock.now
                    do { try await self.refresh(folder) } catch FinderProblem.noSuchItem { return } catch {}
                    // Large folders take many requests, so they are read less often.
                    pause = max(.seconds(30), start.duration(to: .now) * 30)
                }
            })
        }
    }

    func unwatch(_ folder: Int64) {
        watched.withLock { watched in
            guard let known = watched[folder] else { return }
            if known.count > 1 { watched[folder] = (known.count - 1, known.task) } else {
                known.task.cancel()
                watched[folder] = nil
            }
        }
    }

    // MARK: Links and errors

    func link(_ id: Int64) -> URL {
        guard id != 0, let place = try? sync.place(id) else { return AppLink.location(domain).url }
        return AppLink.place(connection: place.connection, bucket: place.bucket, key: place.key).url
    }

    /// Only a few errors have a meaning for the system. It tries again after all others.
    func error(_ error: any Error, at id: Int64? = nil, isListing: Bool = false, isChange: Bool = false) -> NSError {
        func stop(_ code: NSFileProviderError.Code, _ text: String? = nil) -> NSError {
            // The companion extension reads the link, and opens the app there.
            var info: [String: Any] = [AppLink.key: link(id ?? 0).absoluteString]
            if let text { (info[NSLocalizedDescriptionKey], info[NSLocalizedFailureReasonErrorKey]) = (text, text) }
            return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: info)
        }
        switch error {
        case is CancellationError: return CocoaError(.userCancelled) as NSError
        case FinderProblem.noSuchItem: return NSError.fileProviderErrorForNonExistentItem(withIdentifier: Identifier.make(id ?? 0, store)) as NSError
        case FinderProblem.collision(let entry): return NSError.fileProviderErrorForCollision(with: item(entry)) as NSError
        case FinderProblem.kept(let entry): return NSError.fileProviderErrorForRejectedDeletion(of: item(entry)) as NSError
        case FinderProblem.notEmpty: return stop(.directoryNotEmpty)
        case FinderProblem.excluded: return stop(.excludedFromSync)
        case FinderProblem.readOnly: return stop(.cannotSynchronize, "Changes in Finder are off for this connection. You can allow them in the settings of ODF S3.")
        case FinderProblem.tooLarge: return stop(.cannotSynchronize, "This folder has more than \(FinderSync.folderLimit.formatted()) objects. Finder cannot rename or move it.")
        case is CertificateProblem: return stop(.notAuthenticated)
        case let problem as S3Problem:
            switch problem.kind {
            case .keysRejected, .clockDiffers, .wrongRegion, .noSuchBucket: return stop(.notAuthenticated)
            case .denied where isChange: return stop(.cannotSynchronize, "These keys do not have permission for this change.")
            case .denied where isListing: return stop(.notAuthenticated)
            case .denied: return CocoaError(.fileReadNoPermission) as NSError
            case .notFound: return NSError.fileProviderErrorForNonExistentItem(withIdentifier: Identifier.make(id ?? 0, store)) as NSError
            case .other where problem.code?.contains("Quota") == true: return stop(.insufficientQuota)
            case .notSupported where isChange, .other where isChange && (400..<500).contains(problem.status ?? 0):
                return stop(.cannotSynchronize, problem.message ?? "The server refused this change.")
            default: return stop(.serverUnreachable)
            }
        case let error as NSError where error.domain == NSCocoaErrorDomain || error.domain == NSFileProviderErrorDomain: return error
        default: return stop(.serverUnreachable)
        }
    }
}
