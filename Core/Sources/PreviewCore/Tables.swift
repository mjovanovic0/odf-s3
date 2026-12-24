import Foundation

public enum DelimitedText {
    /// Reads CSV or TSV. Quoted fields may hold separators, quotes and line breaks.
    public static func rows(_ text: String, as kind: FileKind, limit: Int = 50_000) -> [[String]] {
        let separator = kind == .tsv ? "\t" : separator(in: text)
        var rows: [[String]] = [], row: [String] = [], field = "", isQuoted = false
        var iterator = text.makeIterator(), pending: Character?
        while rows.count < limit, let letter = pending ?? iterator.next() {
            pending = nil
            if isQuoted {
                if letter != "\"" { field.append(letter); continue }
                pending = iterator.next()
                if pending == "\"" { field.append("\""); pending = nil } else { isQuoted = false }
            } else if letter == "\"", field.isEmpty {
                isQuoted = true
            } else if letter == separator {
                row.append(field)
                field = ""
            } else if letter.isNewline {
                row.append(field)
                field = ""
                if row != [""] { rows.append(row) }
                row = []
            } else {
                field.append(letter)
            }
        }
        if rows.count < limit, !field.isEmpty || !row.isEmpty { rows.append(row + [field]) }
        return rows
    }

    /// Excel writes semicolons in countries where the comma is the decimal mark.
    private static func separator(in text: String) -> Character {
        let line = text.prefix { !$0.isNewline }
        return [",", ";", "\t"].max { first, second in
            line.count { $0 == first } < line.count { $0 == second }
        } ?? ","
    }
}

public enum HexDump {
    public static func text(_ data: Data) -> String {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 16).map { start in
            let row = bytes[start..<min(start + 16, bytes.count)]
            let hex = row.map { String(format: "%02x", $0) }.joined(separator: " ").padding(toLength: 47, withPad: " ", startingAt: 0)
            let plain = String(row.map { (32..<127).contains($0) ? Character(UnicodeScalar($0)) : "." })
            return String(format: "%08x", start) + "  " + hex + "  " + plain
        }.joined(separator: "\n")
    }
}
