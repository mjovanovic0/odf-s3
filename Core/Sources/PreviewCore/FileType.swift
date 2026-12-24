import Foundation
import UniformTypeIdentifiers

/// How a file is shown.
public enum FileKind: String, CaseIterable, Sendable {
    case json, yaml, xml, toml, markdown, csv, tsv, text, quickLook, zip, tar, binary

    public var label: String {
        switch self {
        case .json: "JSON"
        case .yaml: "YAML"
        case .xml: "XML"
        case .toml: "TOML"
        case .markdown: "Markdown"
        case .csv: "CSV"
        case .tsv: "TSV"
        case .text: "Text"
        case .quickLook: "Quick Look"
        case .zip: "ZIP archive"
        case .tar: "TAR archive"
        case .binary: "Hex"
        }
    }

    /// The rest can be shown from the first part of a file.
    public var needsWholeFile: Bool { [.quickLook, .zip, .tar].contains(self) }
    public var isText: Bool { !needsWholeFile && self != .binary }
}

/// What a file is, from its extension first, then its content type, then its first bytes.
public struct FileType: Equatable, Sendable {
    public var kind: FileKind
    /// Gzip around the file named by `kind`.
    public var isGzipped: Bool
    /// The name to show, such as "PDF" or "Gzip, JSON".
    public var label: String
    /// For the temporary copy given to Quick Look, which goes by the extension.
    public var fileExtension: String?
    /// The extension and content type said nothing, so the first bytes have to decide.
    public var isGuess = false

    public init(kind: FileKind, isGzipped: Bool = false, label: String? = nil, fileExtension: String? = nil) {
        self.kind = kind
        self.isGzipped = isGzipped
        self.label = (isGzipped ? "Gzip, " : "") + (label ?? kind.label)
        self.fileExtension = fileExtension
    }

    /// - Parameter bytes: the first bytes, unpacked when `isGzipped` was reported for the same name.
    public static func detect(name: String, contentType: String? = nil, bytes: Data? = nil) -> FileType {
        var name = name.lowercased()[...], isGzipped = false
        if name.hasSuffix(".tgz") { return FileType(kind: .tar, isGzipped: true) }
        if name.hasSuffix(".gz") {
            isGzipped = true
            name = name.dropLast(3)
        }
        if let found = byExtension(String(name)) ?? (isGzipped ? nil : byContentType(contentType)) ?? bytes.flatMap(byBytes) {
            if found.isGzipped { return found }
            return FileType(kind: found.kind, isGzipped: isGzipped, label: found.kind == .quickLook ? found.label : nil,
                            fileExtension: found.fileExtension)
        }
        var unknown = FileType(kind: .binary, isGzipped: isGzipped, label: "Unknown type")
        unknown.isGuess = true
        return unknown
    }

    private static let extensions: [String: FileKind] = {
        let lists: [(FileKind, String)] = [
            (.json, "json geojson webmanifest har ipynb sarif"), (.yaml, "yaml yml"), (.toml, "toml"),
            // SVG and HTML stay source text: rendering them could load remote content.
            (.xml, "xml xsd xsl xslt pom plist svg rss atom wsdl html htm xhtml"),
            (.markdown, "md markdown"), (.csv, "csv"), (.tsv, "tsv tab"), (.zip, "zip jar war ear whl"), (.tar, "tar"),
            (.text, """
            txt text log out err conf cfg ini env properties sql sh bash zsh fish ps1 bat cmd py rb pl php js mjs cjs ts tsx jsx \
            java kt kts groovy gradle scala go rs c h cc cpp hpp m mm swift cs fs vb lua r jl dart ex exs erl hs clj tf hcl \
            css scss less vue svelte graphql proto diff patch jsonl ndjson lock pem crt cer csr adoc rst tex srt vtt eml ics \
            gitignore dockerignore editorconfig sha256 sha512 md5 asc
            """),
        ]
        var result: [String: FileKind] = [:]
        for (kind, list) in lists { for word in list.split(whereSeparator: \.isWhitespace) { result[String(word)] = kind } }
        return result
    }()

    private static let officeExtensions: Set<String> = [
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "odt", "ods", "odp", "pages", "numbers", "key",
    ]

    private static func byExtension(_ name: String) -> FileType? {
        let file = name.split(separator: "/").last.map(String.init) ?? name
        if ["dockerfile", "containerfile", "makefile", "jenkinsfile", "license", "readme"].contains(file) { return FileType(kind: .text) }
        guard let dot = file.lastIndex(of: "."), file.index(after: dot) != file.endIndex else { return nil }
        let ending = String(file[file.index(after: dot)...])
        if let kind = extensions[ending] { return FileType(kind: kind) }
        return UTType(filenameExtension: ending).flatMap { quickLook($0, ending) }
    }

    private static func byContentType(_ text: String?) -> FileType? {
        guard let mime = text?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        switch mime {
        case "application/json": return FileType(kind: .json)
        case "application/yaml", "application/x-yaml", "text/yaml", "text/x-yaml": return FileType(kind: .yaml)
        case "application/xml", "text/xml", "image/svg+xml", "text/html", "application/xhtml+xml": return FileType(kind: .xml)
        case "application/toml": return FileType(kind: .toml)
        case "text/markdown": return FileType(kind: .markdown)
        case "text/csv": return FileType(kind: .csv)
        case "text/tab-separated-values": return FileType(kind: .tsv)
        case "application/zip": return FileType(kind: .zip)
        case "application/x-tar": return FileType(kind: .tar)
        // Often set for files nobody looked at, so the bytes decide.
        case "text/plain", "application/octet-stream", "binary/octet-stream": return nil
        default:
            if mime.hasSuffix("+json") { return FileType(kind: .json) }
            if mime.hasSuffix("+xml") { return FileType(kind: .xml) }
            if let type = UTType(mimeType: mime), let ending = type.preferredFilenameExtension { return quickLook(type, ending) }
            return mime.hasPrefix("text/") ? FileType(kind: .text) : nil
        }
    }

    private static func quickLook(_ type: UTType, _ ending: String) -> FileType? {
        let shown: [UTType] = [.image, .pdf, .audio, .movie]
        guard officeExtensions.contains(ending) || shown.contains(where: type.conforms(to:)), !type.conforms(to: .svg) else { return nil }
        return FileType(kind: .quickLook, label: ending.uppercased(), fileExtension: ending)
    }

    private static func byBytes(_ data: Data) -> FileType? {
        if data.isEmpty { return FileType(kind: .text) }
        let bytes = [UInt8](data.prefix(1024))
        func starts(_ text: String) -> Bool { bytes.starts(with: text.utf8) }
        func starts(_ values: [UInt8]) -> Bool { bytes.starts(with: values) }
        if starts([0x1F, 0x8B]) { return FileType(kind: .text, isGzipped: true) }
        if starts("PK\u{3}\u{4}") || starts("PK\u{5}\u{6}") { return FileType(kind: .zip) }
        if bytes.count > 262, bytes[257..<262].elementsEqual("ustar".utf8) { return FileType(kind: .tar) }
        for (start, ending) in [("%PDF-", "pdf"), ("GIF8", "gif"), ("ID3", "mp3"), ("OggS", "ogg")] where starts(start) {
            return FileType(kind: .quickLook, label: ending.uppercased(), fileExtension: ending)
        }
        for (start, ending) in [([0x89, 0x50, 0x4E, 0x47], "png"), ([0xFF, 0xD8, 0xFF], "jpg"), ([0x49, 0x49, 0x2A, 0], "tiff")] as [([UInt8], String)]
        where starts(start) { return FileType(kind: .quickLook, label: ending.uppercased(), fileExtension: ending) }
        if bytes.count > 12, bytes[4..<8].elementsEqual("ftyp".utf8) { return FileType(kind: .quickLook, label: "MP4", fileExtension: "mp4") }

        guard let text = PlainText.decode(data.prefix(4096), strict: true) else { return FileType(kind: .binary) }
        let start = text.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if start.hasPrefix("<?xml") { return FileType(kind: .xml) }
        if start.hasPrefix("---\n") || start.hasPrefix("apiVersion:") { return FileType(kind: .yaml) }
        if start.hasPrefix("{\"") || start.hasPrefix("{\n") || start.hasPrefix("[{") || start.hasPrefix("[\n") { return FileType(kind: .json) }
        return FileType(kind: .text)
    }
}

public enum PlainText {
    /// Decodes text that may be cut off in the middle of a character. With `strict`, nil when it looks binary.
    public static func decode(_ data: Data, strict: Bool = false) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data.count % 2 == 0 ? data : data.dropLast(), encoding: .utf16)
        }
        if strict, data.contains(0) { return nil }
        for cut in 0..<4 where cut == 0 || data.suffix(cut).first.map({ $0 >= 0xC0 }) == true {
            if let text = String(data: data.dropLast(cut), encoding: .utf8) { return text.first == "\u{FEFF}" ? String(text.dropFirst()) : text }
        }
        // Old Windows files. Every byte means something there, so control characters give binaries away.
        if strict, data.contains(where: { $0 < 32 && ![9, 10, 12, 13, 27].contains($0) }) { return nil }
        return String(data: data, encoding: .windowsCP1250) ?? String(decoding: data, as: UTF8.self)
    }
}
