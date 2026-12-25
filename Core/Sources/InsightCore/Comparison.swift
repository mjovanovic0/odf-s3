import Foundation
import S3Core

/// The differences between two folders. Keys are without the prefix of the folder.
public struct Comparison: Sendable {
    public enum State: Sendable, CaseIterable { case onlyLeft, onlyRight, different, unsure, same }

    public struct Item: Sendable, Identifiable, Equatable {
        public var id: String
        public var left: S3Object?, right: S3Object?
        public var state: State
    }

    public let items: [Item]

    public init(_ left: [S3Object], prefix leftPrefix: String, _ right: [S3Object], prefix rightPrefix: String) {
        func byName(_ objects: [S3Object], _ prefix: String) -> [String: S3Object] {
            // The object that stands for the folder itself is not a difference.
            Dictionary(objects.filter { $0.key != prefix }.map { (String($0.key.dropFirst(prefix.count)), $0) }) { $1 }
        }
        let left = byName(left, leftPrefix), right = byName(right, rightPrefix)
        items = Set(left.keys).union(right.keys).sorted().map { name in
            Item(id: name, left: left[name], right: right[name], state: Self.state(left[name], right[name]))
        }
    }

    public func count(_ state: State) -> Int { items.count { $0.state == state } }

    static func state(_ left: S3Object?, _ right: S3Object?) -> State {
        guard let left else { return .onlyRight }
        guard let right else { return .onlyLeft }
        guard left.size == right.size else { return .different }
        if left.size == 0 { return .same }
        guard let first = left.etag, let second = right.etag else { return .unsure }
        if first == second { return .same }
        // The ETag of an upload in parts depends on the parts, so the same contents can have two.
        return isSimple(first) && isSimple(second) ? .different : .unsure
    }

    private static func isSimple(_ etag: String) -> Bool {
        let text = etag.trimmingCharacters(in: ["\""])
        return text.count == 32 && text.allSatisfy(\.isHexDigit)
    }
}

/// The lines that differ between two texts.
public enum LineDiff {
    public enum Change: Sendable { case same, removed, added, skipped }
    public struct Line: Sendable, Equatable { public var change: Change, text: String }

    /// - Parameter context: how many equal lines to keep around a difference.
    /// - Returns: nil when finding them would take too long.
    public static func lines(_ old: String, _ new: String, context: Int = 3) -> [Line]? {
        let old = split(old), new = split(new)
        // Equal lines at both ends need no work, and most files have many.
        var start = 0, end = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        while end < min(old.count, new.count) - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
        let before = Array(old[start..<(old.count - end)]), after = Array(new[start..<(new.count - end)])
        guard before.count * after.count <= 25_000_000 else { return nil }
        var removed: Set<Int> = [], added: Set<Int> = []
        for change in after.difference(from: before) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var all = old[..<start].map { Line(change: .same, text: $0) }, left = 0, right = 0
        while left < before.count || right < after.count {
            if left < before.count, removed.contains(left) { all.append(.init(change: .removed, text: before[left])); left += 1 }
            else if right < after.count, added.contains(right) { all.append(.init(change: .added, text: after[right])); right += 1 }
            else { all.append(.init(change: .same, text: before[left])); left += 1; right += 1 }
        }
        all += old[(old.count - end)...].map { Line(change: .same, text: $0) }
        return shorten(all, context)
    }

    private static func split(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false) { $0.isNewline }.map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func shorten(_ lines: [Line], _ context: Int) -> [Line] {
        var isNear = [Bool](repeating: false, count: lines.count)
        for index in lines.indices where lines[index].change != .same {
            for near in max(0, index - context)...min(lines.count - 1, index + context) { isNear[near] = true }
        }
        var result: [Line] = [], skipped = 0
        func close() { if skipped > 0 { result.append(.init(change: .skipped, text: "\(skipped)")) }; skipped = 0 }
        for index in lines.indices {
            if isNear[index] { close(); result.append(lines[index]) } else { skipped += 1 }
        }
        close()
        return result
    }
}
