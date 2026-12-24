import AppKit
import FileProvider
import FinderCore
import Observation
import S3Core

/// Keeps the location in Finder equal to the saved connections.
@MainActor @Observable
final class FinderLocations {
    /// Why Finder doesn't show the location.
    private(set) var problem: String?
    /// Files that were not uploaded when their location was removed.
    private(set) var kept: URL?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var known: [S3Connection]?
    /// Raised when an old location can't be used any more, and must be made again.
    private static let version = 4

    /// Runs one after the other, because each run compares with what the last one left.
    func update(_ connections: [S3Connection]) {
        let shown = UserDefaults.standard.object(forKey: Preference.showsInFinder) as? Bool ?? true ? connections : []
        guard shown != known else { return }
        known = shown
        let previous = task
        task = Task {
            await previous?.value
            await apply(isShown: !shown.isEmpty)
        }
    }

    func finish() async { await task?.value }
    func dismissKept() { kept = nil }

    private func apply(isShown: Bool) async {
        do {
            // The name is part of the folder's name in CloudStorage. The sidebar shows the name of the app.
            let location = NSFileProviderDomain(identifier: .init(FinderFiles.location), displayName: "Buckets")
            var isThere = false
            for domain in try await NSFileProviderManager.domains() {
                if isShown, domain.identifier == location.identifier, domain.userInfo?["version"] as? Int == Self.version {
                    isThere = true
                    continue
                }
                // Files that were not uploaded are never thrown away.
                // The system names a folder also when there was nothing to keep.
                if let folder = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData),
                   try FileManager.default.fileExists(atPath: folder.path) && !FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0 != ".DS_Store" }).isEmpty { kept = folder }
            }
            if isThere, let manager = NSFileProviderManager(for: location) {
                // New keys or an accepted certificate can solve what went wrong before.
                for code in [NSFileProviderError.notAuthenticated, .cannotSynchronize, .serverUnreachable] { try? await manager.signalErrorResolved(NSFileProviderError(code)) }
                try? await manager.signalEnumerator(for: .workingSet)
            } else {
                FinderFiles.remove()
                guard isShown else { return problem = nil }
                location.supportsSyncingTrash = false
                location.userInfo = ["version": Self.version]
                try await NSFileProviderManager.add(location)
            }
            let isOff = try await NSFileProviderManager.domains().contains { $0.identifier == location.identifier && !$0.userEnabled }
            problem = isOff ? "ODF S3 is off in System Settings, under Login Items & Extensions." : nil
        } catch { problem = "Finder did not change its location. \(error.localizedDescription)" }
    }
}
