import Foundation
import Testing
@testable import PreviewCore

@Suite struct FileTypeTests {
    @Test(arguments: [
        ("a/manifest.json", FileKind.json), ("values.yml", .yaml), ("pom.xml", .xml), ("Cargo.toml", .toml), ("README.md", .markdown),
        ("export.CSV", .csv), ("export.tsv", .tsv), ("server.log", .text), ("Main.java", .text), ("build/Dockerfile", .text),
        ("photo.HEIC", .quickLook), ("handbook.pdf", .quickLook), ("plan.docx", .quickLook), ("clip.mp4", .quickLook),
        ("a.zip", .zip), ("a.tar", .tar),
        // Rendering these could load remote content.
        ("logo.svg", .xml), ("index.html", .xml),
    ]) func extensionDecides(name: String, kind: FileKind) {
        let type = FileType.detect(name: name, contentType: "application/octet-stream", bytes: Data([0, 1, 2]))
        #expect(type.kind == kind && !type.isGzipped)
    }

    @Test(arguments: [("data.json.gz", FileKind.json), ("a.tar.gz", .tar), ("a.tgz", .tar), ("server.log.gz", .text)])
    func gzipKeepsTheInnerType(name: String, kind: FileKind) {
        #expect(FileType.detect(name: name) == FileType(kind: kind, isGzipped: true))
    }

    @Test func contentTypeComesBeforeBytes() {
        #expect(FileType.detect(name: "report", contentType: "application/json; charset=utf-8", bytes: Data("%PDF-1.7".utf8)).kind == .json)
        #expect(FileType.detect(name: "scan", contentType: "image/png").fileExtension == "png")
    }

    @Test(arguments: [
        ("%PDF-1.7", FileKind.quickLook), ("{\"a\": 1}", .json), ("<?xml version=\"1.0\"?><a/>", .xml), ("---\na: 1", .yaml),
        ("just words", .text), ("PK\u{3}\u{4}", .zip), ("\u{0}\u{1}\u{2}", .binary), ("", .text), ("čšž", .text),
    ]) func bytesDecideLast(content: String, kind: FileKind) {
        #expect(FileType.detect(name: "object", contentType: "binary/octet-stream", bytes: Data(content.utf8)).kind == kind)
    }

    @Test func gzipIsSeenInTheBytes() {
        #expect(FileType.detect(name: "object", bytes: Data([0x1F, 0x8B, 8, 0])).isGzipped)
    }

    @Test func unknownWithoutBytesIsAGuess() {
        #expect(FileType.detect(name: "object").isGuess)
        #expect(!FileType.detect(name: "object", bytes: Data("x".utf8)).isGuess)
    }

    @Test func textCutInsideACharacter() {
        #expect(PlainText.decode(Data("ab č".utf8).dropLast(), strict: true) == "ab ")
        #expect(PlainText.decode(Data([0x9A, 0x20, 0x9E]), strict: true) == "š ž")
    }
}
