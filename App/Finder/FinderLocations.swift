import AppKit
import FileProvider
import FinderCore
import Observation
import S3Core

/// Keeps the locations in Finder equal to the switches in Settings.
@MainActor @Observable
final class FinderLocations {
    /// Why Finder doesn't show a location.
    private(set) var problem: String?
    /// Files that were not uploaded when their location was removed.
    private(set) var kept: URL?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var known: [S3Connection]?
    /// Raised when old locations can't be used any more, and must be made again.
    private static let version = 2

    /// Runs one after the other, because each run compares with what the last one left.
    func update(_ connections: [S3Connection]) {
        let shown = connections.filter(\.isInFinder)
        guard shown != known else { return }
        known = shown
        let previous = task, names = Set(shown.map(\.finderLocation))
        task = Task {
            await previous?.value
            await apply(names)
        }
    }

    func finish() async { await task?.value }
    func dismissKept() { kept = nil }

    private func apply(_ names: Set<String>) async {
        do {
            var found = try await NSFileProviderManager.domains()
            for domain in found where !names.contains(domain.identifier.rawValue) || domain.userInfo?["version"] as? Int != Self.version {
                // Files that were not uploaded are never thrown away.
                // The system names a folder also when there was nothing to keep.
                if let folder = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData),
                   try FileManager.default.fileExists(atPath: folder.path) && !FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0 != ".DS_Store" }).isEmpty { kept = folder }
                FinderFiles.remove(domain.identifier.rawValue)
                found.removeAll { $0.identifier == domain.identifier }
            }
            for name in names {
                let domain = NSFileProviderDomain(identifier: .init(name), displayName: name)
                if found.contains(where: { $0.identifier == domain.identifier }) {
                    guard let manager = NSFileProviderManager(for: domain) else { continue }
                    // New keys, an accepted certificate or a switch can solve what went wrong before.
                    for code in [NSFileProviderError.notAuthenticated, .cannotSynchronize, .serverUnreachable] { try? await manager.signalErrorResolved(NSFileProviderError(code)) }
                    try? await manager.signalEnumerator(for: .workingSet)
                } else {
                    domain.supportsSyncingTrash = false
                    domain.userInfo = ["version": Self.version]
                    FinderFiles.remove(name)
                    try await NSFileProviderManager.add(domain)
                }
            }
            let disabled = try await NSFileProviderManager.domains().filter { names.contains($0.identifier.rawValue) && !$0.userEnabled }.map(\.displayName).sorted()
            problem = disabled.isEmpty ? nil : "\(disabled.joined(separator: ", ")) is off in System Settings, under Login Items & Extensions."
        } catch { problem = "Finder did not change its locations. \(error.localizedDescription)" }
    }
}
