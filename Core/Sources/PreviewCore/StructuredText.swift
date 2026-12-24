import Foundation
import Yams

/// The first mistake in a file.
public struct SyntaxProblem: Error, Equatable, Sendable {
    public var line: Int?
    public var message: String
}

public enum StructuredText {
    /// The formatted text. JSON and XML are laid out again. YAML and TOML keep their own layout,
    /// because it holds comments and is already readable.
    public static func format(_ text: String, as kind: FileKind) throws(SyntaxProblem) -> String {
        switch kind {
        case .json: return try JSONLayout.format(text)
        case .yaml:
            do {
                var documents = try Yams.compose_all(yaml: text)
                while documents.next() != nil {}
                // Mistakes end the sequence instead of being thrown.
                if let error = documents.error { throw error }
            } catch let error as YamlError {
                throw yamlProblem(error)
            } catch { throw SyntaxProblem(message: error.localizedDescription) }
            return text
        case .xml: return try xml(text)
        default: return text
        }
    }

    private static func yamlProblem(_ error: YamlError) -> SyntaxProblem {
        switch error {
        case .scanner(_, let problem, let mark, _), .parser(_, let problem, let mark, _), .composer(_, let problem, let mark, _):
            SyntaxProblem(line: mark.line, message: problem)
        default: SyntaxProblem(message: "not valid YAML")
        }
    }

    private static func xml(_ text: String) throws(SyntaxProblem) -> String {
        do {
            // Never reads other files or servers the document points to.
            let document = try XMLDocument(xmlString: text, options: [.nodeLoadExternalEntitiesNever, .nodePreserveCDATA])
            return String(decoding: document.xmlData(options: [.nodePrettyPrint, .nodePreserveCDATA]), as: UTF8.self)
        } catch {
            // Such as "Line 3: Opening and ending tag mismatch".
            let first = error.localizedDescription.split(separator: "\n").first.map(String.init) ?? "not valid XML"
            guard let match = first.firstMatch(of: /^Line (\d+): (.*)$/) else { throw SyntaxProblem(message: first) }
            throw SyntaxProblem(line: Int(match.1), message: String(match.2).trimmingCharacters(in: .whitespaces))
        }
    }
}

/// Checks JSON and lays it out again. Keeps the order of names and the exact spelling of numbers,
/// which `JSONSerialization` doesn't.
struct JSONLayout {
    static func format(_ text: String) throws(SyntaxProblem) -> String {
        var layout = JSONLayout(bytes: Array(text.utf8))
        layout.skipSpace()
        try layout.document()
        layout.skipSpace()
        guard layout.position == layout.bytes.count else { throw layout.problem("more text after the end") }
        return String(decoding: layout.output, as: UTF8.self)
    }

    private let bytes: [UInt8]
    private var position = 0
    private var line = 1
    private var output: [UInt8] = []

    private init(bytes: [UInt8]) {
        self.bytes = bytes
        output.reserveCapacity(bytes.count * 2)
    }

    private var next: UInt8? { position < bytes.count ? bytes[position] : nil }
    private func problem(_ message: String) -> SyntaxProblem { SyntaxProblem(line: line, message: message) }
    private func unexpected(_ wanted: String) -> SyntaxProblem {
        guard let next else { return problem("the file ends where \(wanted) must follow") }
        return problem("expected \(wanted), found “\(next < 128 ? String(UnicodeScalar(next)) : "…")”")
    }

    private mutating func skipSpace() {
        while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 {
            if byte == 10 { line += 1 }
            position += 1
        }
    }

    private mutating func newLine(_ depth: Int) {
        output.append(10)
        output.append(contentsOf: repeatElement(32, count: depth * 2))
    }

    /// Works through nested values with its own stack, so deep files can't exhaust the thread's.
    private mutating func document() throws(SyntaxProblem) {
        let quote = UInt8(ascii: "\""), brace = UInt8(ascii: "{"), bracket = UInt8(ascii: "[")
        var open: [UInt8] = []
        while true {
            // One value, or the start of one.
            if let first = next, first == brace || first == bracket {
                guard open.count < 1000 else { throw problem("nested too deeply") }
                let close = first + 2
                output.append(first)
                position += 1
                skipSpace()
                if next == close {
                    output.append(close)
                    position += 1
                } else {
                    open.append(close)
                    newLine(open.count)
                    if first == brace { try name() }
                    continue
                }
            } else if next == quote {
                try string()
            } else {
                try word()
            }
            // What follows a finished value: the end of its parents, or the next item.
            while let close = open.last {
                skipSpace()
                if next == close {
                    open.removeLast()
                    newLine(open.count)
                    output.append(close)
                    position += 1
                    continue
                }
                guard next == UInt8(ascii: ",") else { throw unexpected("“,” or “\(String(UnicodeScalar(close)))”") }
                output.append(UInt8(ascii: ","))
                position += 1
                skipSpace()
                newLine(open.count)
                if close == brace + 2 { try name() }
                break
            }
            if open.isEmpty { return }
        }
    }

    private mutating func name() throws(SyntaxProblem) {
        guard next == UInt8(ascii: "\"") else { throw unexpected("a name in quotes") }
        try string()
        skipSpace()
        guard next == UInt8(ascii: ":") else { throw unexpected("“:”") }
        position += 1
        output.append(contentsOf: ": ".utf8)
        skipSpace()
    }

    private mutating func string() throws(SyntaxProblem) {
        let start = position
        position += 1
        while let byte = next, byte != UInt8(ascii: "\"") {
            guard byte >= 32 else { throw problem("a text has no end quote") }
            position += byte == UInt8(ascii: "\\") ? 2 : 1
        }
        guard position < bytes.count else { throw problem("a text has no end quote") }
        position += 1
        output.append(contentsOf: bytes[start..<position])
    }

    private mutating func word() throws(SyntaxProblem) {
        let start = position
        while let byte = next, (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                || byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") { position += 1 }
        let word = String(decoding: bytes[start..<position], as: UTF8.self)
        guard ["true", "false", "null"].contains(word) || word.wholeMatch(of: /-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?/) != nil else {
            position = start
            throw unexpected("a value")
        }
        output.append(contentsOf: word.utf8)
    }
}
