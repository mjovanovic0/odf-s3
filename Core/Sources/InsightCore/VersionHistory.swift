import Foundation
import S3Core

/// A folder at each moment, from all versions of its objects.
public struct VersionHistory: Sendable {
    public enum Change: Sendable { case none, changed, deleted }

    public struct Item: Sendable, Identifiable, Equatable {
        public var version: S3Version
        /// What happened to the object after that moment.
        public var change: Change
        /// When it happened first.
        public var changed: Date?
        public var id: String { version.key }
    }

    /// The oldest first.
    private let versions: [String: [S3Version]]
    /// Each moment when something changed, the oldest first.
    public let moments: [Date]

    /// - Parameter versions: as the server lists them, the newest of each key first.
    public init(_ versions: [S3Version]) {
        var grouped: [String: [S3Version]] = [:]
        for version in versions { grouped[version.key, default: []].append(version) }
        // Dates have whole seconds. For two versions of one second, the order of the server decides.
        self.versions = grouped.mapValues { list in
            list.enumerated().sorted { ($0.element.modified, $1.offset) < ($1.element.modified, $0.offset) }.map(\.element)
        }
        moments = Set(versions.map(\.modified)).sorted()
    }

    /// The objects that were there at a moment, by key.
    public func objects(at moment: Date) -> [Item] {
        versions.values.compactMap { list in
            guard let index = list.lastIndex(where: { $0.modified <= moment }), !list[index].isDeletion else { return nil }
            let next = list.indices.contains(index + 1) ? list[index + 1] : nil
            return Item(version: list[index], change: next == nil ? .none : list[list.count - 1].isDeletion ? .deleted : .changed, changed: next?.modified)
        }
        .sorted { $0.id < $1.id }
    }
}
