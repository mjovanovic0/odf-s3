import Foundation
import Testing
@testable import S3Core

@Suite struct ChangeTests {
    @Test func downloadPathsStayInTheFolderAndNeverCollide() {
        func paths(_ keys: [String], _ existing: [String] = []) -> [String] {
            DownloadPlan.paths(for: keys.map { $0.split(separator: "/", omittingEmptySubsequences: false).map(String.init) }, existing: existing).paths
        }
        #expect(paths(["2026/a.txt", "2026/11/b.txt", "2026/11/"]) == ["2026/a.txt", "2026/11/b.txt", "2026/11/"])
        #expect(paths(["2026/a.txt", "2026/b.txt"], ["2026"]) == ["2026 2/a.txt", "2026 2/b.txt"])
        #expect(paths(["f/../../escape.txt", "f//x", "f/."]) == ["f/_/_/escape.txt", "f/_/x", "f/_ 2"])
        #expect(paths(["f/A.txt", "f/a.txt", "f/a.TXT"]) == ["f/A.txt", "f/a 2.txt", "f/a 3.TXT"])
        #expect(paths(["f/x", "f/x/y"]) == ["f/x 2", "f/x/y"])
        #expect(paths(["f/\u{010D}.txt", "f/c\u{030C}.txt"]) == ["f/\u{010D}.txt", "f/c\u{030C} 2.txt"])
        #expect(paths(["notes.txt", "Foo/a", "foo/a"], ["NOTES.txt"]) == ["notes 2.txt", "Foo/a", "foo 2/a"])
        #expect(DownloadPlan.paths(for: [["f", "a"], ["f", "A"]], existing: []).renamed == 1)
    }

    @Test func uploadKeepsStructure() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "odf-s3-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["set/a.txt", "set/sub/b.txt", "set/.DS_Store", "set/sub/.hidden", "other/a.txt", "c\u{030C}.txt"] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "set/loop"), withDestinationURL: root)
        let plan = UploadPlan.items(for: ["set", "other/a.txt", "c\u{030C}.txt"].map { root.appending(path: $0) } + [root.appending(path: "other/a.txt")], into: "in/")
        #expect(Set(plan.items.map { Array($0.key.unicodeScalars) }) == Set(["in/set/a.txt", "in/set/sub/b.txt", "in/set/sub/.hidden", "in/a.txt", "in/\u{010D}.txt"].map { Array($0.unicodeScalars) }))
        #expect(plan.skipped.first { $0.reason == .sameKey }?.item.key == "in/a.txt")
        #expect(plan.skipped.first { $0.reason == .linkToFolder }?.item.key == "in/set/loop")
        #expect(plan.skipped.count == 2)
        #expect(plan.items.allSatisfy { $0.size == 1 })
    }

    @Test func largeFilesFitIn10000Parts() {
        #expect(S3Service.partSize(for: 100 << 20) == 8 << 20)
        for size: Int64 in [80 << 30, 5 << 40] { #expect(size / Int64(S3Service.partSize(for: size)) < 10_000) }
    }

    @Test func tagRules() {
        #expect(S3Service.tagProblem([("team", "platform"), ("empty", "")]) == nil)
        #expect(S3Service.tagProblem((0..<11).map { ("k\($0)", "") }) != nil)
        for bad in [[("", "x")], [("a", "1"), ("a", "2")], [("AWS:x", "")], [(String(repeating: "k", count: 129), "")], [("k", String(repeating: "v", count: 257))]] {
            #expect(S3Service.tagProblem(bad) != nil)
        }
    }
}
