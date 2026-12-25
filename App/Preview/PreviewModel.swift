import InsightCore
import Observation
import PreviewCore
import S3Core
import SwiftUI
import UniformTypeIdentifiers

/// Copies for Quick Look. Deleted when the preview closes, and at the next start if the app was killed.
enum TemporaryFiles {
    private static let folder = FileManager.default.temporaryDirectory.appending(path: "net.jovanovich.odf-s3.previews")

    static func removeAll() { try? FileManager.default.removeItem(at: folder) }

    /// A new folder of its own, so the file can keep its name.
    static func make() throws -> URL {
        let new = folder.appending(path: UUID().uuidString)
        // Only this user may read what comes from a bucket.
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return new
    }
}

struct TextPreview {
    var raw: String
    /// Nil when the text is cut off or has a mistake.
    var formatted: String?
    var kind: FileKind
    var problem: SyntaxProblem?
    var firstLine = 1
    /// The line to show and to select.
    var target: Int?
}

/// Loads one object and works out how to show it.
@MainActor @Observable
final class PreviewModel {
    enum Content {
        case nothing
        case loading
        case ask(Int64)
        case downloading(received: Int64, total: Int64)
        case text(TextPreview)
        case markdown(source: String)
        case table([[String]], kind: FileKind)
        case quickLook(URL)
        case archive(ArchiveListing)
        case hex(String)
        case failed(any Error)
    }

    /// The first part of a text, enough for the preview window or for the inspector.
    static let textLimit = 1 << 20, smallTextLimit = 64 << 10
    private static let smallImageLimit: Int64 = 5 << 20
    /// Guards against small files that unpack to fill the disk.
    private nonisolated static let unpackLimit: Int64 = 4 << 30

    let isSmall: Bool
    private(set) var location: ObjectLocation?
    private(set) var object: S3Object?
    private(set) var type: FileType?
    private(set) var content = Content.nothing
    /// Such as "Showing the first 1 MB of 148 MB."
    private(set) var cutNote: String?
    /// Chosen by the user instead of the detected format.
    private(set) var chosenKind: FileKind?

    @ObservationIgnored private var line: Int?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var service: S3Service?

    init(isSmall: Bool = false) { self.isSmall = isSmall }

    func show(_ location: ObjectLocation?, app: AppModel, line: Int? = nil) {
        guard location != self.location || line != self.line else { return }
        close()
        self.location = location
        self.line = line
        guard let location else { return }
        do { service = try app.service(location.connection) } catch { return content = .failed(error) }
        start(delay: true)
    }

    func close() {
        task?.cancel()
        removeCopy()
        location = nil
        line = nil
        object = nil
        type = nil
        chosenKind = nil
        cutNote = nil
        content = .nothing
    }

    func choose(_ kind: FileKind?) {
        chosenKind = kind
        line = nil
        start()
    }

    func reload() { start() }
    func downloadAnyway() { start(mayDownload: true) }

    private func removeCopy() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    private func start(mayDownload: Bool = false, delay: Bool = false) {
        guard let location, let service else { return }
        task?.cancel()
        removeCopy()
        cutNote = nil
        content = .loading
        task = Task {
            do {
                // Holding an arrow key passes over objects without asking the server for each.
                if delay { try await Task.sleep(for: .milliseconds(150)) }
                let object = try await service.head(bucket: location.bucket, key: location.key)
                try Task.checkCancellation()
                self.object = object
                try await load(object, location, service, mayDownload)
            } catch {
                if !Task.isCancelled { content = .failed(error) }
            }
        }
    }

    private func load(_ object: S3Object, _ location: ObjectLocation, _ service: S3Service, _ mayDownload: Bool) async throws {
        var type = FileType.detect(name: location.key, contentType: object.contentType)
        if let chosenKind { type = FileType(kind: chosenKind, isGzipped: type.isGzipped, fileExtension: type.fileExtension) }
        self.type = type

        if let line {
            let window = try await TextWindow.read(service, bucket: location.bucket, object, line: line)
            try Task.checkCancellation()
            content = .text(TextPreview(raw: window.text, kind: .text, firstLine: window.firstLine, target: line))
            if !window.isWhole { cutNote = "Showing only the lines near line \(line.formatted())." }
            return
        }
        if !type.kind.needsWholeFile {
            let limit = isSmall ? Self.smallTextLimit : Self.textLimit
            let start = try await service.read(bucket: location.bucket, object, count: limit)
            let isWhole = object.size <= Int64(limit), kind = chosenKind, expected = type
            let opened = try await Self.background { try Self.open(start, isWhole: isWhole, type: expected, chosen: kind, name: location.key,
                                                                   contentType: object.contentType, isEncoded: object.isEncoded, limit: limit) }
            try Task.checkCancellation()
            type = opened.type
            self.type = type
            if let content = opened.content {
                self.content = content
                if opened.isCut {
                    let part = opened.length.formatted(.byteCount(style: .binary))
                    cutNote = opened.isUnpacked ? "Showing the first \(part), unpacked." : "Showing the first \(part) of \(object.size.formatted(.byteCount(style: .file, spellsOutZero: false)))."
                }
                return
            }
        }

        // The rest needs the whole file.
        if isSmall {
            let isImage = type.fileExtension.flatMap { UTType(filenameExtension: $0) }?.conforms(to: .image) == true
            guard isImage, object.size <= Self.smallImageLimit else { return content = .nothing }
        } else if !mayDownload, object.size > Int64(UserDefaults.standard.integer(forKey: Preference.previewLimit)) * 1_000_000 {
            return content = .ask(object.size)
        }
        let folder = try TemporaryFiles.make()
        self.folder = folder
        let file = folder.appending(path: "download")
        content = .downloading(received: 0, total: object.size)
        try await service.download(bucket: location.bucket, key: location.key, to: file) { [weak self] received in
            Task { @MainActor in
                if let self, case .downloading = self.content, self.folder == folder { self.content = .downloading(received: received, total: object.size) }
            }
        }
        try Task.checkCancellation()
        let name = Downloads.fileName(location.key), found = type, layers = (object.isEncoded ? 1 : 0) + (type.isGzipped ? 1 : 0)
        let result = try await Self.background { () -> Content in
            switch found.kind {
            case .tar: return .archive(try Self.listTar(file, layers: layers))
            case .zip:
                let plain = try Self.unpacked(file, layers: layers)
                return .archive(try ZipReader.list(Data(contentsOf: plain, options: .mappedIfSafe)))
            default:
                let plain = try Self.unpacked(file, layers: layers)
                // Quick Look goes by the extension.
                var shown = name
                if found.isGzipped, shown.lowercased().hasSuffix(".gz") { shown = String(shown.dropLast(3)) }
                if let ending = found.fileExtension, !shown.lowercased().hasSuffix("." + ending) { shown += "." + ending }
                let target = folder.appending(path: shown)
                if plain != target { try FileManager.default.moveItem(at: plain, to: target) }
                return .quickLook(target)
            }
        }
        try Task.checkCancellation()
        content = result
    }

    // MARK: Work off the main thread

    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { try work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private struct Opened: Sendable {
        var type: FileType
        /// Nil when the bytes show that the whole file is needed after all.
        var content: Content?
        var isCut: Bool
        var isUnpacked = false
        var length = 0
    }

    private nonisolated static func open(_ start: Data, isWhole: Bool, type: FileType, chosen: FileKind?, name: String, contentType: String?,
                                         isEncoded: Bool, limit: Int) throws -> Opened {
        var data = start, type = type
        var opened = Opened(type: type, isCut: !isWhole)
        func peel() throws {
            // Some servers or uploads already took the gzip layer off, so look before unpacking.
            guard data.starts(with: [0x1F, 0x8B]) else { return }
            let (inner, isCut) = try Gunzip.start(of: data, limit: limit)
            data = inner
            opened.isCut = opened.isCut || isCut
            opened.isUnpacked = true
        }
        if isEncoded { try peel() }
        if type.isGzipped { try peel() }
        if type.isGuess, chosen == nil {
            type = FileType.detect(name: name, contentType: contentType, bytes: data)
            if type.isGzipped, data.starts(with: [0x1F, 0x8B]) {
                try peel()
                let inner = FileType.detect(name: "", bytes: data)
                type = FileType(kind: inner.kind, isGzipped: true, label: inner.label, fileExtension: inner.fileExtension)
            }
        }
        opened.length = data.count
        opened.type = type
        if type.kind.needsWholeFile { return opened }

        guard type.kind != .binary, let text = PlainText.decode(data, strict: chosen == nil) else {
            opened.content = .hex(HexDump.text(data.prefix(4096)))
            opened.length = min(data.count, 4096)
            opened.isCut = opened.isCut || data.count > 4096
            if type.kind != .binary { opened.type = FileType(kind: .binary, label: "Binary data") }
            return opened
        }
        switch type.kind {
        case .markdown: opened.content = .markdown(source: text)
        case .csv, .tsv: opened.content = .table(DelimitedText.rows(text, as: type.kind), kind: type.kind)
        default:
            var preview = TextPreview(raw: text, kind: type.kind)
            if !opened.isCut, !text.isEmpty {
                do { preview.formatted = try StructuredText.format(text, as: type.kind) } catch { preview.problem = error }
            }
            opened.content = .text(preview)
        }
        return opened
    }

    private nonisolated static func pieces(of file: URL, _ body: (Data) throws -> Bool) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty {
            try Task.checkCancellation()
            if try !body(piece) { return }
        }
    }

    private nonisolated static func isGzip(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: 2) == Data([0x1F, 0x8B])
    }

    private nonisolated static func unpacked(_ file: URL, layers: Int) throws -> URL {
        var file = file
        for layer in 0..<layers {
            guard try isGzip(file) else { break }
            let target = file.deletingLastPathComponent().appending(path: "unpacked-\(layer)")
            try Data().write(to: target)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            let gunzip = Gunzip()
            var written: Int64 = 0
            try pieces(of: file) { piece in
                try gunzip.feed(piece) { data in
                    written += Int64(data.count)
                    guard written <= unpackLimit else { throw ArchiveProblem(message: "The file unpacks to more than 4 GB.") }
                    try output.write(contentsOf: data)
                    return true
                }
                return true
            }
            guard gunzip.isFinished else { throw ArchiveProblem(message: "The gzip data ends too early.") }
            try FileManager.default.removeItem(at: file)
            file = target
        }
        return file
    }

    /// Reads through the archive without unpacking it to disk.
    private nonisolated static func listTar(_ file: URL, layers: Int) throws -> ArchiveListing {
        let file = layers > 1 ? try unpacked(file, layers: layers - 1) : file
        var tar = TarReader()
        if try isGzip(file) {
            let gunzip = Gunzip()
            var goesOn = true
            try pieces(of: file) { piece in
                try gunzip.feed(piece) { goesOn = try tar.feed($0); return goesOn }
                return goesOn
            }
        } else {
            try pieces(of: file) { try tar.feed($0) }
        }
        return tar.listing
    }
}

extension PreviewModel.Content: @unchecked Sendable {}
