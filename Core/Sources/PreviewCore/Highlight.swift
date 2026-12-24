import Foundation

public enum Highlight {
    public enum Style: Sendable { case name, value, comment, keyword }

    /// Coloured parts of a text, in order.
    public static func spans(in text: String, as kind: FileKind) -> [(range: NSRange, style: Style)] {
        guard let (pattern, styles) = rules[kind] else { return [] }
        var spans: [(NSRange, Style)] = []
        pattern.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { match, _, _ in
            guard let match else { return }
            for (index, style) in styles.enumerated() {
                let range = match.range(at: index + 1)
                if range.location != NSNotFound, range.length > 0 { spans.append((range, style)) }
            }
        }
        return spans
    }

    // One group per style, tried from left to right at each position.
    private static let rules: [FileKind: (NSRegularExpression, [Style])] = {
        func rule(_ pattern: String, _ styles: [Style]) -> (NSRegularExpression, [Style]) {
            (try! NSRegularExpression(pattern: pattern, options: .anchorsMatchLines), styles)
        }
        let quoted = #""(?:[^"\\\n]|\\.)*+""#
        return [
            .json: rule(#"(\#(quoted))(?=\s*:)|(\#(quoted)|-?\d[\d.eE+-]*+)|\b(true|false|null)\b"#, [.name, .value, .keyword]),
            .yaml: rule(#"(^[ \t]*+#.*$|(?<=[ \t])#.*$)|(?:^[ \t]*+(?:- ++)*+)((?:\#(quoted)|'[^'\n]*+'|[^\s#:'"-][^:#\n]*+|-[^\s:#][^:#\n]*+)(?::[^\s:#][^:#\n]*+)*+:)(?=\s|$)|(^(?:---|\.\.\.)$)|(\#(quoted)|'[^'\n]*+'|[^\s#-](?:[^#\n]|(?<=\S)#)*+)"#,
                        [.comment, .name, .keyword, .value]),
            .toml: rule(#"(#.*$)|^\s*+(\[[^\n#]*\]|[\w."'-]++(?=\s*=))|(\#(quoted)|'[^'\n]*+'|\b\d[\w:.+-]*+)|\b(true|false)\b"#, [.comment, .name, .value, .keyword]),
            .xml: rule(#"(<!--[\s\S]*?-->)|(</?[\w:.-]++|/?>|\?>|<\?[\w-]++)|([\w:.-]++)(?==["'])|("[^"<]*+"|'[^'<]*+')"#, [.comment, .name, .keyword, .value]),
        ]
    }()
}

/// Which lines can be folded away, from their indentation.
public enum Folding {
    /// First line to the last line it hides. Lines count from 0.
    public static func regions(_ lines: [Substring], as kind: FileKind) -> [Int: Int] {
        guard [.json, .yaml, .xml, .toml].contains(kind) else { return [:] }
        var regions: [Int: Int] = [:]
        var open: [(line: Int, depth: Int)] = []
        var lastFull = -1
        func close(to depth: Int) {
            while let last = open.last, last.depth >= depth {
                if lastFull > last.line { regions[last.line] = lastFull }
                open.removeLast()
            }
        }
        for (index, line) in lines.enumerated() {
            guard let first = line.firstIndex(where: { $0 != " " && $0 != "\t" }) else { continue }
            var depth = line.distance(from: line.startIndex, to: first) * 2
            if kind == .toml { depth = line[first] == "[" ? 0 : 1 }
            // A list may start at the same indentation as the name it belongs to.
            if kind == .yaml, line[first...].hasPrefix("- ") || line[first...] == "-" { depth += 1 }
            close(to: depth)
            open.append((index, depth))
            lastFull = index
        }
        close(to: 0)
        return regions
    }
}
