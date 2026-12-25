import CoreGraphics
import Foundation
import S3Core
import Testing
@testable import InsightCore

private func object(_ key: String, _ size: Int64 = 1, etag: String? = nil, daysAgo: Double? = nil) -> S3Object {
    S3Object(key: key, size: size, modified: daysAgo.map { Date(timeIntervalSince1970: 1_800_000_000 - $0 * 86400) }, etag: etag)
}
private let now = Date(timeIntervalSince1970: 1_800_000_000)

@Suite struct ScanTests {
    @Test func addsUpFolders() {
        var scan = BucketScan()
        scan.add([object("a/b/1", 5), object("a/2", 3), object("top", 2), object("c/", 0)])
        #expect(scan.size == 10 && scan.count == 4 && scan.root.ownSize == 2)
        #expect(scan.children(at: []).map(\.name) == ["a", "c"])
        #expect(scan.folder(at: ["a"])?.size == 8 && scan.folder(at: ["a"])?.ownSize == 3 && scan.folder(at: ["x"]) == nil)
    }

    @Test func keepsTheLargestObjects() {
        var scan = BucketScan()
        scan.add((1...100).map { object("f/\($0)", Int64($0)) })
        #expect(scan.folder(at: ["f"])?.largest.count == BucketScan.largestLimit && scan.folder(at: ["f"])?.largest.values.min() == 85)
    }

    @Test func deepFoldersJoinTheLastLevel() {
        var scan = BucketScan()
        scan.add([object("1/2/3/4/5/6/7/8/x", 4)])
        let last = scan.folder(at: ["1", "2", "3", "4", "5", "6"])
        #expect(last?.ownSize == 4 && last?.children.isEmpty == true)
    }

    @Test func silence() {
        func scan(_ days: [Double]) -> Int? {
            var scan = BucketScan(timeZone: .gmt)
            scan.add(days.map { object("k\($0)", daysAgo: $0) })
            return scan.silentDays(now: now)
        }
        #expect(scan(Array(stride(from: 9, to: 20, by: 1))) == 9)
        #expect(scan(Array(stride(from: 1, to: 20, by: 1))) == nil)
        #expect(scan([9, 10, 11, 15]) == nil)
        #expect(scan([]) == nil)
    }

    @Test(arguments: [[1.0], [6, 6, 4, 3, 2, 2, 1], [1000, 1, 1, 1], [5, 0, 0]]) func blocksFillTheArea(_ values: [Double]) {
        let area = CGRect(x: 10, y: 20, width: 600, height: 300), blocks = Treemap.layout(values, in: area), total = values.reduce(0, +)
        #expect(blocks.count == values.count)
        for (value, block) in zip(values, blocks) {
            #expect(abs(block.width * block.height - value / total * 180_000) < 0.01)
            #expect(area.insetBy(dx: -0.01, dy: -0.01).contains(block) || value == 0)
        }
        for first in blocks.indices { for second in blocks.indices where first < second { #expect(blocks[first].insetBy(dx: 0.01, dy: 0.01).intersection(blocks[second]).width < 0.02 || blocks[first].insetBy(dx: 0.01, dy: 0.01).intersection(blocks[second]).height < 0.02) } }
    }

    @Test func noBlocks() { #expect(Treemap.layout([], in: .init(x: 0, y: 0, width: 1, height: 1)).isEmpty && Treemap.layout([1], in: .zero) == [.zero]) }
}

@Suite struct SearchTests {
    private func search(_ text: String, _ pattern: TextPattern, pieces: Int = 7) -> [TextPattern.Match] {
        var search = TextSearch(pattern), found: [TextPattern.Match] = [], data = Data(text.utf8)
        while !data.isEmpty { found += search.feed(data.prefix(pieces)); data = Data(data.dropFirst(pieces)) }
        return found + search.finish()
    }

    @Test func findsLinesInPieces() throws {
        let text = "one\nTwo error here\r\n\nerror error\nlast Error"
        #expect(search(text, try TextPattern("ERROR")).map(\.line) == [2, 4, 5])
        #expect(search(text, try TextPattern("Error", isCaseSensitive: true)).map(\.line) == [5])
        #expect(search(text, try TextPattern("^err", isExpression: true)).map(\.line) == [4])
        #expect(search(text, try TextPattern("error"), pieces: 1000).map(\.line) == [2, 4, 5])
    }

    @Test func otherLetters() throws {
        let text = "Šuma\nplain\nšuma i ČAJ"
        #expect(search(text, try TextPattern("ŠUMA")).map(\.line) == [1, 3])
        #expect(search(text, try TextPattern("čaj")).map(\.line) == [3])
        let match = try #require(search("ab čž error", try TextPattern("error")).first)
        #expect(Array(match.text)[match.range].map(String.init).joined() == "error")
    }

    @Test func longLinesAreCut() throws {
        let match = try #require(search(String(repeating: "a", count: 500) + "XYZ" + String(repeating: "b", count: 500), try TextPattern("xyz"), pieces: 100).first)
        #expect(match.text.count < 200 && Array(match.text)[match.range].map(String.init).joined() == "XYZ" && match.text.hasPrefix("…") && match.text.hasSuffix("…"))
    }

    @Test func leavesOutBinary() throws {
        var search = TextSearch(try TextPattern("a"))
        #expect(search.feed(Data([0, 1, 2, 97, 10])).isEmpty && search.isText == false && search.finish().isEmpty)
    }

    @Test func wrongExpression() { #expect(throws: (any Error).self) { try TextPattern("(", isExpression: true) } }
}

@Suite struct ComparisonTests {
    @Test func states() {
        let a = "\"0123456789abcdef0123456789abcdef\"", b = "\"ffffffffffffffffffffffffffffffff\"", parts = "\"0123456789abcdef0123456789abcdef-3\""
        #expect(Comparison.state(object("x", 1, etag: a), object("y", 1, etag: a)) == .same)
        #expect(Comparison.state(object("x", 1, etag: a), object("y", 1, etag: b)) == .different)
        #expect(Comparison.state(object("x", 1, etag: a), object("y", 1, etag: parts)) == .unsure)
        #expect(Comparison.state(object("x", 1), object("y", 1)) == .unsure)
        #expect(Comparison.state(object("x", 1, etag: a), object("y", 2, etag: a)) == .different)
        #expect(Comparison.state(object("x", 0), object("y", 0)) == .same)
    }

    @Test func removesPrefixes() {
        let result = Comparison([object("one/"), object("one/a"), object("one/b")], prefix: "one/", [object("b", 1), object("c")], prefix: "")
        #expect(result.items.map(\.id) == ["a", "b", "c"] && result.items.map(\.state) == [.onlyLeft, .unsure, .onlyRight])
    }

    @Test func lineDifferences() throws {
        let lines = try #require(LineDiff.lines("a\nb\nc\nd\ne\nf\n", "a\nb\nc\nX\ne\nf\ng\n", context: 1))
        #expect(lines.map(\.change) == [.skipped, .same, .removed, .added, .same, .same, .added])
        #expect(lines[0].text == "2" && lines[2].text == "d" && lines[3].text == "X")
        #expect(LineDiff.lines("a\r\nb", "a\nb\n")?.map(\.change) == [.skipped])
        #expect(LineDiff.lines((0..<6000).map { "a\($0)" }.joined(separator: "\n"), (0..<6000).map { "b\($0)" }.joined(separator: "\n")) == nil)
        #expect(LineDiff.lines("", "x")?.map(\.change) == [.added] && LineDiff.lines("", "") == [])
    }
}

@Suite struct HistoryTests {
    private func version(_ key: String, _ id: String, _ day: Double, isDeletion: Bool = false) -> S3Version {
        S3Version(key: key, versionID: id, modified: Date(timeIntervalSince1970: day * 86400), size: 1, isLatest: false, isDeletion: isDeletion)
    }

    @Test func eachMoment() {
        let history = VersionHistory([version("a", "3", 9), version("a", "2", 5), version("a", "1", 1), version("b", "gone", 7, isDeletion: true), version("b", "1", 2)])
        #expect(history.moments.count == 5)
        func at(_ day: Double) -> [String] { history.objects(at: Date(timeIntervalSince1970: day * 86400)).map { "\($0.id)\($0.version.versionID) \($0.change)" } }
        #expect(at(0).isEmpty)
        #expect(at(1) == ["a1 changed"])
        #expect(at(6) == ["a2 changed", "b1 deleted"])
        #expect(at(9) == ["a3 none"])
    }

    @Test func sameSecondKeepsTheOrderOfTheServer() {
        let history = VersionHistory([version("a", "new", 1), version("a", "old", 1)])
        #expect(history.objects(at: Date(timeIntervalSince1970: 86400)).map(\.version.versionID) == ["new"])
    }

    @Test func watchFindsChanges() {
        var watch = FolderWatch()
        #expect(watch.look(folders: ["f/"], objects: [object("a", 1, etag: "1")]).isEmpty)
        #expect(watch.look(folders: ["f/", "g/"], objects: [object("a", 1, etag: "2"), object("b")]) == ["a", "b", "g/"])
        #expect(watch.look(folders: [], objects: []).isEmpty)
        #expect(watch.look(folders: ["f/"], objects: []) == ["f/"])
    }
}
