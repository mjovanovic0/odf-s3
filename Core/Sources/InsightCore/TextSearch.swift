import Foundation
import PreviewCore
import S3Core

/// What to look for in the lines of a text.
public struct TextPattern: Sendable {
    public struct Match: Sendable, Equatable {
        /// Counted from 1.
        public var line: Int
        /// The part of the line around the match.
        public var text: String
        /// Where the match is in `text`, in characters.
        public var range: Range<Int>
    }

    private enum Kind: Sendable { case bytes([UInt8], folds: Bool), text(String, String.CompareOptions), expression(NSRegularExpression) }
    private let kind: Kind

    /// Throws when the regular expression has a mistake.
    public init(_ text: String, isExpression: Bool = false, isCaseSensitive: Bool = false) throws {
        if isExpression {
            kind = .expression(try NSRegularExpression(pattern: text, options: isCaseSensitive ? [] : .caseInsensitive))
        } else if isCaseSensitive || text.utf8.allSatisfy({ $0 < 128 }) {
            // Much faster than text, and the same for these.
            kind = .bytes(Array((isCaseSensitive ? text : text.lowercased()).utf8), folds: !isCaseSensitive)
        } else { kind = .text(text, .caseInsensitive) }
    }

    /// The first match in a line.
    fileprivate func range(in line: String) -> Range<String.Index>? {
        switch kind {
        case .bytes(let bytes, let folds): line.range(of: String(decoding: bytes, as: UTF8.self), options: folds ? [.caseInsensitive, .literal] : .literal)
        case .text(let text, let options): line.range(of: text, options: options)
        case .expression(let expression):
            expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)).flatMap { Range($0.range, in: line) }
        }
    }

    /// Where the bytes are in a block of whole lines. Nil when each line must be looked at.
    fileprivate func hits(in block: [UInt8]) -> [Int]? {
        guard case .bytes(let wanted, let folds) = kind, !wanted.isEmpty, !wanted.contains(10) else { return nil }
        let text = folds ? block.map { $0 >= 65 && $0 <= 90 ? $0 | 32 : $0 } : block
        var found: [Int] = []
        text.withUnsafeBytes { text in
            guard let base = text.baseAddress else { return }
            var start = 0
            while start < text.count, let hit = memmem(base + start, text.count - start, wanted, wanted.count) {
                let position = UnsafeRawPointer(hit) - base
                found.append(position)
                // One match for each line is enough.
                guard let end = memchr(hit, 10, text.count - position) else { return }
                start = UnsafeRawPointer(end) - base + 1
            }
        }
        return found
    }
}

/// Looks through a text that arrives in pieces.
public struct TextSearch {
    /// A line that never ends, as in minified files, is searched in parts.
    static let lineLimit = 1 << 20

    private let pattern: TextPattern
    private var rest: [UInt8] = []
    private var line = 1
    /// Nil until the first bytes arrive.
    public private(set) var isText: Bool?

    public init(_ pattern: TextPattern) { self.pattern = pattern }

    public mutating func feed(_ data: Data) -> [TextPattern.Match] {
        if isText == nil, !data.isEmpty { isText = PlainText.decode(data.prefix(4096), strict: true) != nil && !data.prefix(4096).contains(0) }
        guard isText == true else { return [] }
        rest += data
        guard let end = rest.lastIndex(of: 10) else {
            guard rest.count > Self.lineLimit else { return [] }
            defer { rest = [] }
            return search(rest)
        }
        let block = Array(rest[...end])
        rest = Array(rest[(end + 1)...])
        return search(block)
    }

    public mutating func finish() -> [TextPattern.Match] {
        defer { rest = [] }
        return isText == true && !rest.isEmpty ? search(rest) : []
    }

    private mutating func search(_ block: [UInt8]) -> [TextPattern.Match] {
        var found: [TextPattern.Match] = [], number = line
        func add(_ bytes: ArraySlice<UInt8>) {
            let text = PlainText.decode(Data(bytes)) ?? ""
            if let range = pattern.range(in: text) { found.append(Self.excerpt(text, range, line: number)) }
        }
        if let hits = pattern.hits(in: block) {
            var counted = 0
            for hit in hits {
                number += block[counted..<hit].count { $0 == 10 }
                counted = hit
                let start = block[..<hit].lastIndex(of: 10).map { $0 + 1 } ?? 0, end = block[hit...].firstIndex(of: 10) ?? block.count
                add(block[start..<end])
            }
        } else {
            var start = 0
            while start < block.count {
                let end = block[start...].firstIndex(of: 10) ?? block.count
                add(block[start..<end])
                (start, number) = (end + 1, number + 1)
            }
        }
        line += block.count { $0 == 10 }
        return found
    }

    private static func excerpt(_ line: String, _ range: Range<String.Index>, line number: Int) -> TextPattern.Match {
        let start = line.index(range.lowerBound, offsetBy: -60, limitedBy: line.startIndex) ?? line.startIndex
        let matchEnd = line.index(range.lowerBound, offsetBy: 120, limitedBy: range.upperBound) ?? range.upperBound
        let end = line.index(matchEnd, offsetBy: 120, limitedBy: line.endIndex) ?? line.endIndex
        let lead = start == line.startIndex ? "" : "…"
        let text = lead + line[start..<end].map { $0.isNewline || $0 == "\t" ? " " : String($0) }.joined() + (end == line.endIndex ? "" : "…")
        let position = lead.count + line.distance(from: start, to: range.lowerBound)
        return .init(line: number, text: text, range: position..<(position + line.distance(from: range.lowerBound, to: matchEnd)))
    }
}

extension TextPattern {
    /// Searches one object. Nil when it is not text.
    /// - Parameter limit: stops after this many lines.
    public func matches(in object: S3Object, bucket: String, _ service: S3Service, limit: Int) async throws -> [Match]? {
        var search = TextSearch(self), found: [Match] = []
        try await ObjectReader.pieces(service, bucket: bucket, object) {
            found += search.feed($0)
            return search.isText != false && found.count < limit
        }
        if search.isText == false { return nil }
        if found.count < limit { found += search.finish() }
        return Array(found.prefix(limit))
    }
}
