import Foundation
import Testing
@testable import PreviewCore

@Suite struct ContentTests {
    @Test func jsonKeepsOrderAndNumbers() throws {
        let text = #"{"b":1.10,"a":[true,null,{}],"big":12345678901234567890,"s":"\"x\" č"}"#
        #expect(try StructuredText.format(text, as: .json) == """
        {
          "b": 1.10,
          "a": [
            true,
            null,
            {}
          ],
          "big": 12345678901234567890,
          "s": "\\"x\\" č"
        }
        """)
    }

    @Test(arguments: [("{\n\"a\": 1,\n\"b\" 2}", 3), ("[1,\n2,\n]", 3), ("{\"a\": 01}", 1), ("[1] x", 1), ("{\n\"a\": \"x\n\"}", 2), ("[1,\n", 2)])
    func jsonNamesTheLine(text: String, line: Int) {
        #expect(throws: SyntaxProblem.self) { try StructuredText.format(text, as: .json) }
        do { _ = try StructuredText.format(text, as: .json) } catch { #expect(error.line == line) }
    }

    @Test func deepJSONIsRefusedNotCrashed() throws {
        let deep = String(repeating: "[", count: 900) + String(repeating: "]", count: 900)
        #expect(try StructuredText.format(deep, as: .json).count > 900)
        #expect(throws: SyntaxProblem.self) { try StructuredText.format(String(repeating: "[", count: 100_000), as: .json) }
    }

    @Test func yamlNamesTheLine() throws {
        #expect(try StructuredText.format("a: 1 # note\n---\nb: 2\n", as: .yaml) == "a: 1 # note\n---\nb: 2\n")
        do {
            _ = try StructuredText.format("a: 1\nb: [1, 2\nc: 3\n", as: .yaml)
            Issue.record("accepted")
        } catch { #expect(error.line == 3 || error.line == 4) }
    }

    @Test func xmlIsLaidOutAndNeverReadsFiles() throws {
        #expect(try StructuredText.format("<a><b x=\"1\">t</b></a>", as: .xml).contains("\n    <b x=\"1\">t</b>\n"))
        let outside = "<!DOCTYPE a [<!ENTITY x SYSTEM \"file:///etc/hosts\">]><a>&x;</a>"
        let shown = (try? StructuredText.format(outside, as: .xml)) ?? ""
        #expect(!shown.contains("localhost"))
        do {
            _ = try StructuredText.format("<a>\n<b>\n</a>", as: .xml)
            Issue.record("accepted")
        } catch { #expect(error.line == 3) }
    }

    @Test func colours() {
        func parts(_ text: String, _ kind: FileKind, _ style: Highlight.Style) -> [String] {
            Highlight.spans(in: text, as: kind).filter { $0.style == style }.map { (text as NSString).substring(with: $0.range) }
        }
        let yaml = "a: x # note\nlist:\n  - name: api\n    image: host/x:1.2\n  - \"q: r\"\n"
        #expect(parts(yaml, .yaml, .name) == ["a:", "list:", "name:", "image:"])
        #expect(parts(yaml, .yaml, .comment) == ["# note"])
        #expect(parts(yaml, .yaml, .value).map { $0.trimmingCharacters(in: .whitespaces) } == ["x", "api", "host/x:1.2", "\"q: r\""])
        #expect(parts("{\"a\": \"b\", \"c\": [1, true]}", .json, .name) == ["\"a\"", "\"c\""])
        #expect(parts("{\"a\": \"b\", \"c\": [1, true]}", .json, .value) == ["\"b\"", "1"])
    }

    @Test func folding() {
        func regions(_ text: String, _ kind: FileKind) -> [Int: Int] { Folding.regions(text.split(separator: "\n", omittingEmptySubsequences: false), as: kind) }
        #expect(regions("a:\n  b: 1\n\n  c: 2\nd: 3", .yaml) == [0: 3])
        #expect(regions("list:\n- a: 1\n  b: 2\n- c\nz: 1", .yaml) == [0: 3, 1: 2])
        #expect(regions("{\n  \"a\": [\n    1\n  ]\n}", .json) == [0: 3, 1: 2])
        #expect(regions("[a]\nx = 1\n[b]\ny = 2", .toml) == [0: 1, 2: 3])
    }

    @Test func delimited() {
        #expect(DelimitedText.rows("a,b\r\n\"x, \"\"y\"\"\nz\",2\n", as: .csv) == [["a", "b"], ["x, \"y\"\nz", "2"]])
        #expect(DelimitedText.rows("a;b\n1,5;2", as: .csv) == [["a", "b"], ["1,5", "2"]])
        #expect(DelimitedText.rows("a\tb,c", as: .tsv) == [["a", "b,c"]])
    }

    @Test func hex() {
        #expect(HexDump.text(Data("PK\u{1}".utf8)).hasPrefix("00000000  50 4b 01"))
        #expect(HexDump.text(Data("PK\u{1}".utf8)).hasSuffix("  PK."))
    }

    /// Builds real archives with the tools macOS ships.
    @Test func archives() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = String(repeating: "deep-folder/", count: 20)
        try FileManager.default.createDirectory(at: folder.appending(path: "in/" + long), withIntermediateDirectories: true)
        try Data(repeating: 65, count: 700_000).write(to: folder.appending(path: "in/big.txt"))
        try Data("x".utf8).write(to: folder.appending(path: "in/\(long)č.txt"))
        for command in ["tar -cf a.tar in", "tar --format gnutar -czf a.tgz in", "zip -qr a.zip in"] {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = ["-c", command]
            process.currentDirectoryURL = folder
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        func check(_ listing: ArchiveListing) {
            #expect(listing.entries.contains(ArchiveEntry(path: "in/big.txt", size: 700_000)))
            #expect(listing.entries.contains { $0.path.hasPrefix("in/\(long)") && $0.path.hasSuffix(".txt") && $0.size == 1 })
        }
        // Small pieces, so entries are split across them.
        var tar = TarReader()
        let data = try Data(contentsOf: folder.appending(path: "a.tar"))
        for start in stride(from: 0, to: data.count, by: 777) {
            if try !tar.feed(data[start..<min(start + 777, data.count)]) { break }
        }
        check(tar.listing)
        var packed = TarReader()
        try Gunzip().feed(Data(contentsOf: folder.appending(path: "a.tgz"))) { try packed.feed($0) }
        check(packed.listing)
        check(try ZipReader.list(Data(contentsOf: folder.appending(path: "a.zip"))))
    }

    @Test func damagedArchives() {
        #expect(throws: ArchiveProblem.self) { try ZipReader.list(Data("not a zip at all, just some words".utf8)) }
        #expect(throws: ArchiveProblem.self) { try ZipReader.list(Data([0x50, 0x4B, 5, 6] + [UInt8](repeating: 0xFF, count: 18))) }
        #expect(throws: ArchiveProblem.self) { var tar = TarReader(); _ = try tar.feed(Data(repeating: 1, count: 1024)) }
        #expect(throws: ArchiveProblem.self) { try Gunzip.start(of: Data("plain".utf8), limit: 10) }
    }

    @Test func gunzipStopsAtTheLimit() throws {
        let hello = Data(base64Encoded: "H4sIAAAAAAAAA8tIzcnJVyjPL8pJAQCFEUoNCwAAAA==")!
        #expect(try Gunzip.start(of: hello, limit: 100) == (Data("hello world".utf8), false))
        #expect(try Gunzip.start(of: hello, limit: 5) == (Data("hello".utf8), true))
        #expect(try Gunzip.start(of: hello + hello, limit: 100).data == Data("hello worldhello world".utf8))
        #expect(try Gunzip.start(of: hello.dropLast(12), limit: 100).isCut)
    }
}
