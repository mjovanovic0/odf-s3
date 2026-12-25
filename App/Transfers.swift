import Observation
import S3Core
import SwiftUI
import UniformTypeIdentifiers

/// Why the app itself left something out. Trying again would not help.
enum TransferProblem: String, Error {
    case sameKey = "Another file in this upload has the same key"
    case unreadable = "The app cannot read this file or folder"
    case linkToFolder = "The app does not follow links to folders"
    case appeared = "Someone stored an object with this key after you started"
    case noFiles = "There are no files to upload"
    case noObjects = "There are no objects to download"
}

/// One upload, delete or download of any number of objects.
@MainActor @Observable
final class Transfer: Identifiable {
    enum Action { case upload, delete, download, copy, restore }
    enum State { case preparing, running, done, cancelled, failed }

    struct Item: Sendable {
        var key: String
        var size: Int64 = 0
        /// The file to read or to write. Ends in "/" for a folder without contents.
        var file: URL?
        /// The user agreed to replace what is there.
        var replaces = false
        /// The old version to use.
        var versionID: String?
        /// When the app last looked if the key is free.
        var checked = Date.distantPast
    }

    struct Failure: Identifiable { let id = UUID(); var item: Item, error: any Error }

    let action: Action
    let connection: S3Connection
    let bucket: String
    /// What a title names: the folder for an upload, or what is downloaded.
    let name: String
    /// The folder whose contents change.
    let prefix: String

    fileprivate(set) var state = State.preparing
    fileprivate(set) var total = 0
    fileprivate(set) var done = 0
    fileprivate(set) var totalBytes: Int64 = 0
    fileprivate(set) var failures: [Failure] = []
    /// Set when the work did not start.
    fileprivate(set) var problem: (any Error)?
    /// Downloads: the new file or folder, and how many objects got another name.
    fileprivate(set) var result: URL?
    fileprivate(set) var renamed = 0

    fileprivate var finishedBytes: Int64 = 0
    /// Bytes of items that are not finished, by position.
    fileprivate var partial: [Int: Int64] = [:]
    fileprivate var started = Date.now
    @ObservationIgnored fileprivate var task: Task<Void, Never>?
    @ObservationIgnored fileprivate var retry: (([Item]?) -> Void)?

    fileprivate init(_ action: Action, _ connection: S3Connection, bucket: String, name: String, prefix: String) {
        (self.action, self.connection, self.bucket, self.name, self.prefix) = (action, connection, bucket, name, prefix)
    }

    var isActive: Bool { state == .preparing || state == .running }
    var bytes: Int64 { finishedBytes + partial.values.reduce(0, +) }
    var fraction: Double? {
        guard state == .running, total > 0 else { return nil }
        return action == .delete || action == .restore || totalBytes == 0 ? Double(done + failures.count) / Double(total) : min(1, Double(bytes) / Double(totalBytes))
    }
    var retryable: [Item] { failures.filter { !($0.error is TransferProblem) }.map(\.item) }
    var place: String { "\(bucket) on \(connection.cluster ?? connection.name)" }

    private var things: String { counted(total, action == .upload ? "file" : "object") }

    var title: String {
        if let problem { return Explanation.reason(problem, connection: connection) }
        switch (action, state) {
        case (.upload, .preparing): return "Preparing the upload to \(name)"
        case (.upload, .running): return "Uploading \(things) to \(name)"
        case (.upload, .done): return "Uploaded \(things) to \(name)"
        case (.upload, .cancelled): return "Upload cancelled. The app uploaded \(done.formatted()) of \(things) to \(name)"
        case (.upload, .failed): return "The app did not upload \(failures.count.formatted()) of \(things)"
        case (.delete, .preparing), (.delete, .running): return "Deleting \(things) from \(bucket)"
        case (.delete, .done): return "Deleted \(things) from \(bucket)"
        case (.delete, .cancelled): return "Delete cancelled. The app deleted \(done.formatted()) of \(things)"
        case (.delete, .failed): return "The app did not delete \(failures.count.formatted()) of \(things)"
        case (.download, .preparing), (.download, .running): return "Downloading \(name)"
        case (.download, .done):
            guard total > 1, let result else { return "Downloaded \(name)" }
            let names = renamed == 0 ? "" : ". \(renamed.formatted()) \(renamed == 1 ? "has a new name" : "have new names"), because macOS cannot use the names in the bucket."
            return "Downloaded \(things) to \(result.lastPathComponent)\(names)"
        case (.download, .cancelled): return "Download cancelled. The app saved \(done.formatted()) of \(things)"
        case (.copy, .preparing), (.copy, .running): return "Copying \(things) to \(name)"
        case (.copy, .done): return "Copied \(things) to \(name)"
        case (.copy, .cancelled): return "Copy cancelled. The app copied \(done.formatted()) of \(things)"
        case (.copy, .failed): return "The app did not copy \(failures.count.formatted()) of \(things)"
        case (.restore, .preparing), (.restore, .running): return "Restoring \(things) in \(bucket)"
        case (.restore, .done): return "Restored \(things) in \(bucket)"
        case (.restore, .cancelled): return "Restore cancelled. The app restored \(done.formatted()) of \(things)"
        case (.restore, .failed): return "The app did not restore \(failures.count.formatted()) of \(things)"
        case (.download, .failed): return "The app did not download \(failures.count.formatted()) of \(things)"
        }
    }

    /// Such as "706 of 1,284 objects, 1.9 GB of 3.4 GB, 12 seconds left".
    var progressText: String {
        guard state == .running else { return total == 0 ? "" : "\(total.formatted()) found" }
        var parts: [String] = []
        if total > 1, action != .upload { parts.append("\(done.formatted()) of \(total.formatted())" + (action == .download || action == .copy ? " objects" : "")) }
        if action != .delete, action != .restore { parts.append("\(size(bytes)) of \(size(totalBytes))") }
        let elapsed = Date.now.timeIntervalSince(started)
        if let fraction, fraction > 0, elapsed > 1 {
            let left = Duration.seconds((elapsed / fraction * (1 - fraction)).rounded(.up))
            parts.append(left.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1)) + " left")
        }
        return parts.joined(separator: ", ")
    }
}

func counted(_ count: Int, _ word: String) -> String { "\(count.formatted()) \(word)\(count == 1 ? "" : "s")" }
func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file, spellsOutZero: false)) }

@MainActor @Observable
final class Transfers {
    /// Objects were added or removed.
    struct Change: Equatable { let id = UUID(); var connectionID: S3Connection.ID, bucket: String, prefix: String }

    private(set) var items: [Transfer] = []
    private(set) var lastChange: Change?

    var isRunning: Bool { items.contains(where: \.isActive) }
    func cancel(_ transfer: Transfer) { transfer.task?.cancel() }
    func dismiss(_ transfer: Transfer) { items.removeAll { $0 === transfer } }

    func retry(_ transfer: Transfer) {
        dismiss(transfer)
        transfer.retry?(transfer.problem == nil ? transfer.retryable : nil)
    }

    /// Waits a few seconds, so that uploads in parts can be removed from the server.
    func stopAll() async {
        let tasks = items.filter(\.isActive).compactMap(\.task)
        tasks.forEach { $0.cancel() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for task in tasks { await task.value } }
            group.addTask { try? await Task.sleep(for: .seconds(5)) }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: The three actions

    /// - Parameter ask: shows the question about objects that would be replaced.
    func upload(_ files: [URL], to target: BrowserModel.UploadTarget, ask: @escaping @MainActor (OverwriteQuestion) async throws -> Void) {
        let service = target.service, bucket = target.bucket, prefix = target.prefix
        func start(_ again: [Transfer.Item]?) {
            let transfer = Transfer(.upload, target.connection, bucket: bucket, name: prefix.isEmpty ? bucket : prefix, prefix: prefix)
            transfer.retry = { start($0) }
            run(transfer, batch: 1, parallel: 4) {
                if let again { return again }
                let plan = await Task.detached { UploadPlan.items(for: files, into: prefix) }.value
                if plan.items.isEmpty && plan.skipped.isEmpty { throw TransferProblem.noFiles }
                transfer.total = plan.items.count
                let existing = try await Self.existing(plan.items, folders: files.map { prefix + $0.lastPathComponent.precomposedStringWithCanonicalMapping + "/" }, service, bucket)
                let checked = Date.now
                var items = plan.items.map { Transfer.Item(key: $0.key, size: $0.size, file: $0.file, replaces: existing[$0.key] != nil, checked: checked) }
                if !existing.isEmpty {
                    let question = OverwriteQuestion(target, conflicts: plan.items.compactMap { item in existing[item.key].map { (item, $0) } }, total: plan.items.count)
                    try await ask(question)
                    switch await question.answer() {
                    case .cancel: throw CancellationError()
                    case .onlyNew: items.removeAll(where: \.replaces)
                    case .replace: break
                    }
                }
                transfer.failures = plan.skipped.map { skipped in
                    let problem: TransferProblem = switch skipped.reason { case .sameKey: .sameKey; case .unreadable: .unreadable; case .linkToFolder: .linkToFolder }
                    return .init(item: .init(key: skipped.item.key, file: skipped.item.file), error: problem)
                }
                return items
            } work: { items, progress in
                guard let item = items.first, let file = item.file else { return [] }
                // A long upload gives others time to store something under a key that was free.
                if !item.replaces, Date.now.timeIntervalSince(item.checked) > 10, try await service.existing(bucket: bucket, key: item.key) != nil {
                    throw TransferProblem.appeared
                }
                let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
                try await service.upload(file, bucket: bucket, key: item.key, contentType: type, progress: progress)
                return []
            }
        }
        start(nil)
    }

    /// The objects these files would replace.
    private static func existing(_ items: [UploadItem], folders: [String], _ service: S3Service, _ bucket: String) async throws -> [String: S3Object] {
        // A folder that is new on the server can't hold anything to replace.
        var new: [String] = []
        for folder in Set(folders) where items.contains(where: { $0.key.hasPrefix(folder) }) {
            do {
                let page = try await service.list(bucket: bucket, prefix: folder, limit: 1)
                if page.objects.isEmpty, page.folders.isEmpty, page.next == nil { new.append(folder) }
            } catch let problem as S3Problem where problem.kind == .denied {}  // Then the app asks for each key.
        }
        let doubtful = items.filter { item in !new.contains { item.key.hasPrefix($0) } }
        return try await withThrowingTaskGroup(of: S3Object?.self) { group in
            var found: [String: S3Object] = [:]
            for (index, item) in doubtful.enumerated() {
                if index >= 12, let object = try await group.next() ?? nil { found[object.key] = object }
                group.addTask { try await service.existing(bucket: bucket, key: item.key) }
            }
            for try await object in group { if let object { found[object.key] = object } }
            return found
        }
    }

    func delete(_ objects: [Transfer.Item], from chosen: ChosenRows) {
        let service = chosen.service, bucket = chosen.bucket
        func start(_ items: [Transfer.Item]) {
            let transfer = Transfer(.delete, chosen.connection, bucket: bucket, name: bucket, prefix: chosen.prefix)
            transfer.retry = { start($0 ?? items) }
            run(transfer, batch: S3Service.deleteLimit, parallel: 2) { items } work: { items, _ in
                // A request that is on its way is finished, so that the count at the end is right.
                let failures = try await Task.detached { try await service.delete(bucket: bucket, keys: items.map(\.key)) }.value
                return failures.map { ($0.key, $0.error) }
            }
        }
        start(objects)
    }

    /// Copies objects between two folders, through this Mac. Never replaces an object.
    func copy(_ objects: [S3Object], from source: ComparePlace, to target: ComparePlace) {
        func start(_ items: [Transfer.Item]) {
            let transfer = Transfer(.copy, target.connection, bucket: target.bucket, name: target.folder, prefix: target.prefix)
            transfer.retry = { start($0 ?? items) }
            let folder = try? TemporaryFiles.make()
            run(transfer, batch: 1, parallel: 3) { items } work: { items, progress in
                guard let item = items.first else { return [] }
                guard let folder else { throw CocoaError(.fileWriteNoPermission) }
                let file = folder.appending(path: UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: file) }
                let object = try await source.service.download(bucket: source.bucket, key: source.prefix + item.key.dropFirst(target.prefix.count), to: file)
                // As late as possible, because the download can take long.
                if try await target.service.existing(bucket: target.bucket, key: item.key) != nil { throw TransferProblem.appeared }
                try await target.service.upload(file, bucket: target.bucket, key: item.key, contentType: object.contentType,
                                                contentEncoding: object.isEncoded ? object.contentEncoding : nil, metadata: object.metadata, progress: progress)
                return []
            } finish: { if let folder { try? FileManager.default.removeItem(at: folder) } }
        }
        start(objects.map { .init(key: target.prefix + $0.key.dropFirst(source.prefix.count), size: $0.size) })
    }

    /// Stores old versions again, on the server.
    func restore(_ versions: [S3Version], from chosen: ChosenRows) {
        let service = chosen.service, bucket = chosen.bucket
        func start(_ items: [Transfer.Item]) {
            let transfer = Transfer(.restore, chosen.connection, bucket: bucket, name: bucket, prefix: chosen.prefix)
            transfer.retry = { start($0 ?? items) }
            run(transfer, batch: 1, parallel: 4) { items } work: { items, _ in
                guard let item = items.first, let version = item.versionID else { return [] }
                try await service.restore(bucket: bucket, key: item.key, versionID: version)
                return []
            }
        }
        start(versions.map { .init(key: $0.key, size: $0.size, versionID: $0.versionID) })
    }

    /// Saves one object. Replaces `target`, because the save panel asked about that.
    func download(_ source: ObjectLocation, versionID: String? = nil, with service: S3Service, to target: URL) {
        download(source.connection, service, source.bucket, name: source.name, near: target, replaces: true) { transfer in
            transfer.result = target
            return [.init(key: source.key, size: try await service.head(bucket: source.bucket, key: source.key, versionID: versionID).size, file: target, versionID: versionID)]
        }
    }

    /// Saves objects and folders in `folder`. Never replaces a file.
    func download(_ chosen: ChosenRows, to folder: URL) {
        let service = chosen.service, name = chosen.folders.count == 1 && chosen.objects.isEmpty ? chosen.folders[0] : counted(chosen.folders.count + chosen.objects.count, "item")
        download(chosen.connection, service, chosen.bucket, name: name, near: folder.appending(path: "x"), replaces: false) { transfer in
            var objects = chosen.objects
            for prefix in chosen.folders {
                try await service.listAll(bucket: chosen.bucket, prefix: prefix) { page in
                    await MainActor.run {
                        objects += page
                        transfer.total = objects.count
                    }
                }
            }
            if objects.isEmpty { throw TransferProblem.noObjects }
            let keys = objects.map { object in
                var parts = object.key.dropFirst(chosen.prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                // An object that stands for a folder is usually empty. If not, its contents are saved too.
                if parts.last == "", object.size > 0 { parts[parts.count - 1] = "_" }
                return parts
            }
            let existing = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            let plan = await Task.detached { [keys] in DownloadPlan.paths(for: keys, existing: existing) }.value
            transfer.renamed = plan.renamed
            let isOneFolder = chosen.folders.count == 1 && chosen.objects.isEmpty
            transfer.result = isOneFolder ? folder.appending(path: String(plan.paths[0].prefix { $0 != "/" }), directoryHint: .isDirectory) : folder
            return zip(objects, plan.paths).map { object, path in
                .init(key: object.key, size: object.size, file: folder.appending(path: path, directoryHint: path.hasSuffix("/") ? .isDirectory : .notDirectory))
            }
        }
    }

    private func download(_ connection: S3Connection, _ service: S3Service, _ bucket: String, name: String, near target: URL, replaces: Bool,
                          prepare: @escaping @MainActor (Transfer) async throws -> [Transfer.Item]) {
        func start(_ again: [Transfer.Item]?, _ result: URL?) {
            let transfer = Transfer(.download, connection, bucket: bucket, name: name, prefix: "")
            transfer.result = result
            transfer.retry = { [weak transfer] in start($0, transfer?.result) }
            // Files are complete before they appear in the folder.
            let part = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            run(transfer, batch: 1, parallel: 4) {
                if let again { return again }
                return try await prepare(transfer)
            } work: { items, progress in
                let manager = FileManager.default
                guard let item = items.first, let file = item.file else { return [] }
                if file.hasDirectoryPath {
                    try manager.createDirectory(at: file, withIntermediateDirectories: true)
                    return []
                }
                guard let part else { throw CocoaError(.fileWriteNoPermission) }
                let temporary = part.appending(path: UUID().uuidString)
                defer { try? manager.removeItem(at: temporary) }
                try await service.download(bucket: bucket, key: item.key, versionID: item.versionID, to: temporary, progress: progress)
                if replaces, manager.fileExists(atPath: file.path) { _ = try manager.replaceItemAt(file, withItemAt: temporary) } else {
                    if !replaces { try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true) }
                    try manager.moveItem(at: temporary, to: file)
                }
                return []
            } finish: { if let part { try? FileManager.default.removeItem(at: part) } }
        }
        start(nil, nil)
    }

    // MARK: Running

    private enum Outcome: Sendable { case finished([(String, any Error)]), failed(any Error), cancelled }

    /// Does the work in batches, several at a time. A failed item doesn't stop the others, unless they would fail in the same way.
    private func run(_ transfer: Transfer, batch: Int, parallel: Int, prepare: @escaping @MainActor () async throws -> [Transfer.Item],
                     work: @escaping @Sendable ([Transfer.Item], @escaping @Sendable (Int64) -> Void) async throws -> [(String, any Error)],
                     finish: @escaping @MainActor () -> Void = {}) {
        items.append(transfer)
        transfer.task = Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transfer")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                finish()
            }
            let all: [Transfer.Item]
            do {
                all = try await prepare()
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled || error is CancellationError { return dismiss(transfer) }
                (transfer.problem, transfer.state) = (error, .failed)
                return
            }
            transfer.total = all.count + transfer.failures.count
            transfer.totalBytes = all.reduce(0) { $0 + $1.size }
            transfer.started = .now
            transfer.state = .running

            var stopped: (any Error)?, wasCancelled = false
            @MainActor func receive(_ result: (Int, Outcome)?) {
                guard let (start, outcome) = result else { return }
                let items = all[start..<min(start + batch, all.count)]
                transfer.partial[start] = nil
                switch outcome {
                case .cancelled: wasCancelled = true
                case .failed(let error):
                    transfer.failures += items.map { .init(item: $0, error: error) }
                    if Self.stopsEverything(error) { stopped = error }
                case .finished(let failures):
                    let errors = Dictionary(failures) { first, _ in first }
                    for item in items {
                        if let error = errors[item.key] { transfer.failures.append(.init(item: item, error: error)) } else {
                            transfer.done += 1
                            transfer.finishedBytes += item.size
                        }
                    }
                }
            }
            await withTaskGroup(of: (Int, Outcome).self) { group in
                var running = 0
                for start in stride(from: 0, to: all.count, by: batch) {
                    if running == parallel {
                        receive(await group.next())
                        running -= 1
                    }
                    if Task.isCancelled { wasCancelled = true; break }
                    if let stopped {
                        transfer.failures += all[start...].map { .init(item: $0, error: stopped) }
                        break
                    }
                    let items = Array(all[start..<min(start + batch, all.count)])
                    group.addTask {
                        do {
                            return (start, .finished(try await work(items) { sent in
                                Task { @MainActor in if transfer.state == .running, transfer.partial[start] ?? 0 < sent { transfer.partial[start] = sent } }
                            }))
                        } catch is CancellationError { return (start, .cancelled) } catch { return (start, .failed(error)) }
                    }
                    running += 1
                }
                while let result = await group.next() { receive(result) }
            }
            transfer.partial = [:]
            transfer.state = wasCancelled ? .cancelled : transfer.failures.isEmpty ? .done : .failed
            if transfer.action != .download, transfer.done > 0 || !transfer.failures.isEmpty || wasCancelled {
                lastChange = Change(connectionID: transfer.connection.id, bucket: transfer.bucket, prefix: transfer.prefix)
            }
        }
    }

    private static func stopsEverything(_ error: any Error) -> Bool {
        if error is CertificateProblem { return true }
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return true }
        guard let problem = error as? S3Problem else { return false }
        return switch problem.kind {
        case .unreachable, .keysRejected, .clockDiffers, .noSuchBucket, .wrongRegion: true
        default: false
        }
    }
}

@MainActor enum Downloads {
    /// Asks where to save, then starts. One object gets a file name, anything else a folder.
    static func ask(for chosen: ChosenRows, app: AppModel) {
        if chosen.folders.isEmpty, chosen.objects.count == 1 {
            return ask(for: ObjectLocation(connection: chosen.connection, bucket: chosen.bucket, key: chosen.objects[0].key), app: app)
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Download"
        panel.message = chosen.folders.count == 1 && chosen.objects.isEmpty ? "Choose where to save the folder \(chosen.folders[0])."
            : "Choose a folder for \(chosen.folders.count + chosen.objects.count) items."
        show(panel, on: NSApp.keyWindow) { app.transfers.download(chosen, to: $0) }
    }

    static func ask(for object: ObjectLocation, versionID: String? = nil, app: AppModel, window: NSWindow? = NSApp.keyWindow) {
        guard let service = try? app.service(object.connection) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(object.key)
        panel.isExtensionHidden = false
        show(panel, on: window) { app.transfers.download(object, versionID: versionID, with: service, to: $0) }
    }

    static func show(_ panel: NSSavePanel, on window: NSWindow?, _ done: @escaping @MainActor (URL) -> Void) {
        let finish: (NSApplication.ModalResponse) -> Void = { if $0 == .OK, let url = panel.url { done(url) } }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Keys may hold anything, so only the last part is used, and never "." or "..".
    static func fileName(_ key: String) -> String {
        let name = key.split(separator: "/").last.map(String.init) ?? ""
        return ["", ".", ".."].contains(name) ? "object" : name.replacingOccurrences(of: "\0", with: "")
    }
}

/// One line per action, at the bottom of the window.
struct TransferList: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel

    var body: some View {
        let items = app.transfers.items
        if !items.isEmpty {
            VStack(spacing: 0) {
                Divider()
                ScrollView {
                    VStack(spacing: 8) { ForEach(items.reversed()) { TransferRow(transfer: $0, browser: browser) } }.padding(12)
                }
                .frame(maxHeight: 150)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct TransferRow: View {
    @Environment(AppModel.self) private var app
    let transfer: Transfer
    let browser: BrowserModel

    var body: some View {
        HStack(spacing: 10) {
            if transfer.isActive {
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                ProgressView(value: transfer.fraction).progressViewStyle(.linear)
                    .id(transfer.fraction == nil)  // The bar would go on showing only activity.
                    .frame(minWidth: 80).accessibilityLabel(transfer.title)
                Text(transfer.progressText).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                Button("Cancel") { app.transfers.cancel(transfer) }
            } else {
                if transfer.state == .failed {
                    Label(transfer.title, systemImage: "exclamationmark.triangle").foregroundStyle(.red).lineLimit(1)
                        .help((transfer.problem as? S3Problem)?.report ?? transfer.title)
                } else {
                    Text(transfer.title).lineLimit(1).truncationMode(.middle).help(transfer.title)
                }
                Spacer()
                if transfer.action == .download, transfer.done > 0, let result = transfer.result {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result]) }
                }
                if !transfer.failures.isEmpty { Button("Show") { if browser.dialog == nil, browser.sheet == nil { browser.dialog = .failures(transfer) } } }
                if transfer.problem != nil { Button("Try again") { app.transfers.retry(transfer) } }
                if !transfer.retryable.isEmpty { Button("Retry failed items") { app.transfers.retry(transfer) } }
                Button("Dismiss", systemImage: "xmark") { app.transfers.dismiss(transfer) }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .controlSize(.small)
    }
}
