import CoreGraphics
import Foundation
import S3Core

/// The sizes in a bucket, added up folder by folder.
public struct BucketScan: Sendable {
    public struct Folder: Sendable {
        public internal(set) var name: String
        public internal(set) var size: Int64 = 0
        public internal(set) var count = 0
        /// Of the objects directly in it, and of folders below the deepest level that is kept.
        public internal(set) var ownSize: Int64 = 0
        public internal(set) var ownCount = 0
        /// The largest objects directly in it, by name. In no order.
        public internal(set) var largest: [String: Int64] = [:]
        /// Positions in `folders`.
        var children: [String: Int] = [:]
    }

    /// Deeper folders count as part of the last level. Some tools make a folder for each object.
    static let depth = 6, folderLimit = 200_000, largestLimit = 16

    private var folders = [Folder(name: "")]
    public private(set) var newest: Date?
    /// Days with new objects, counted from 1970 in the user's time zone.
    private var days: Set<Int> = []
    private let offset: TimeInterval

    public init(timeZone: TimeZone = .current) { offset = TimeInterval(timeZone.secondsFromGMT()) }

    public var root: Folder { folders[0] }
    public var size: Int64 { root.size }
    public var count: Int { root.count }

    public mutating func add(_ objects: [S3Object]) {
        for object in objects {
            var position = 0
            folders[0].size += object.size
            folders[0].count += 1
            let parts = object.key.split(separator: "/", maxSplits: Self.depth, omittingEmptySubsequences: false).dropLast()
            for part in parts {
                let name = String(part)
                if let known = folders[position].children[name] { position = known } else {
                    guard folders.count < Self.folderLimit else { break }
                    folders.append(Folder(name: name))
                    folders[position].children[name] = folders.count - 1
                    position = folders.count - 1
                }
                folders[position].size += object.size
                folders[position].count += 1
            }
            folders[position].ownSize += object.size
            folders[position].ownCount += 1
            keepLargest(object, in: position)
            if let date = object.modified {
                newest = max(newest ?? date, date)
                days.insert(day(date))
            }
        }
    }

    private mutating func keepLargest(_ object: S3Object, in position: Int) {
        guard object.size > 0 else { return }
        let count = folders[position].largest.count
        if count >= Self.largestLimit {
            guard let smallest = folders[position].largest.min(by: { $0.value < $1.value }), smallest.value < object.size else { return }
            folders[position].largest[smallest.key] = nil
        }
        folders[position].largest[object.key.split(separator: "/").last.map(String.init) ?? object.key] = object.size
    }

    private func day(_ date: Date) -> Int { Int(((date.timeIntervalSince1970 + offset) / 86400).rounded(.down)) }

    public func folder(at path: [String]) -> Folder? {
        var position = 0
        for name in path {
            guard let next = folders[position].children[name] else { return nil }
            position = next
        }
        return folders[position]
    }

    /// The folders in a folder, the largest first.
    public func children(at path: [String]) -> [Folder] {
        (folder(at: path)?.children.values.map { folders[$0] } ?? []).sorted { ($0.size, $1.name) > ($1.size, $0.name) }
    }

    /// Days without new objects, if there were some each day in the week before that. A backup that stopped looks like this.
    public func silentDays(now: Date = .now) -> Int? {
        guard let newest else { return nil }
        let last = day(newest), silent = day(now) - last
        return silent >= 2 && (0..<7).allSatisfy { days.contains(last - $0) } ? silent : nil
    }
}

/// Places blocks so that their areas have the ratio of their values, and none is very thin.
public enum Treemap {
    /// - Parameter values: the largest first. The result has a place for each.
    public static func layout(_ values: [Double], in area: CGRect) -> [CGRect] {
        let total = values.reduce(0, +)
        guard total > 0, area.width > 0, area.height > 0 else { return values.map { _ in .zero } }
        let scale = area.width * area.height / total
        var rest = area, result: [CGRect] = [], start = 0
        while start < values.count {
            let side = min(rest.width, rest.height)
            var end = start, sum = 0.0, best = Double.infinity
            while end < values.count {
                let next = sum + values[end] * scale
                guard next > 0, side > 0 else { end += 1; continue }
                // The worst ratio of a block in this strip, if it takes one more.
                let depth = next / side
                let worst = values[start...end].reduce(1.0) { worst, value in
                    let length = value * scale / depth
                    return length > 0 ? max(worst, depth / length, length / depth) : worst
                }
                if worst > best { break }
                (best, sum, end) = (worst, next, end + 1)
            }
            let depth = side > 0 ? sum / side : 0
            var position = rest.width >= rest.height ? rest.minY : rest.minX
            for value in values[start..<end] {
                let length = depth > 0 ? value * scale / depth : 0
                result.append(rest.width >= rest.height ? CGRect(x: rest.minX, y: position, width: depth, height: length)
                                                        : CGRect(x: position, y: rest.minY, width: length, height: depth))
                position += length
            }
            rest = rest.width >= rest.height ? CGRect(x: rest.minX + depth, y: rest.minY, width: max(0, rest.width - depth), height: rest.height)
                                             : CGRect(x: rest.minX, y: rest.minY + depth, width: rest.width, height: max(0, rest.height - depth))
            start = end
        }
        return result
    }
}
