import Observation
import S3Core
import SwiftUI

@MainActor @Observable
final class Transfer: Identifiable {
    enum State { case running, done, failed(any Error) }

    let source: ObjectLocation
    let target: URL
    fileprivate(set) var state = State.running
    fileprivate(set) var received: Int64 = 0
    fileprivate(set) var total: Int64?
    fileprivate let started = Date.now
    @ObservationIgnored fileprivate var task: Task<Void, Never>?

    fileprivate init(_ source: ObjectLocation, to target: URL) {
        self.source = source
        self.target = target
    }

    /// Such as "34 MB of 184 MB, 12 seconds left".
    var progressText: String {
        guard let total else { return "Starting" }
        let bytes = "\(received.formatted(.byteCount(style: .file, spellsOutZero: false))) of \(total.formatted(.byteCount(style: .file, spellsOutZero: false)))"
        let elapsed = Date.now.timeIntervalSince(started)
        guard received > 0, elapsed > 1 else { return bytes }
        let left = Duration.seconds((Double(total - received) / Double(received) * elapsed).rounded(.up))
        return bytes + ", " + left.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide, maximumUnitCount: 1)) + " left"
    }
}

@MainActor @Observable
final class Transfers {
    private(set) var items: [Transfer] = []

    func download(_ source: ObjectLocation, with service: S3Service, to target: URL) {
        let transfer = Transfer(source, to: target)
        items.append(transfer)
        transfer.task = Task {
            do {
                try await Self.run(transfer, service)
                transfer.state = .done
            } catch is CancellationError {
                dismiss(transfer)
            } catch { transfer.state = .failed(error) }
        }
    }

    func cancel(_ transfer: Transfer) { transfer.task?.cancel() }
    func dismiss(_ transfer: Transfer) { items.removeAll { $0 === transfer } }

    /// Downloads beside the target first, so a failure never leaves half a file, or replaces a good one.
    private static func run(_ transfer: Transfer, _ service: S3Service) async throws {
        let manager = FileManager.default, target = transfer.target
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? manager.removeItem(at: folder) }
        let part = folder.appending(path: "download")
        transfer.total = try await service.head(bucket: transfer.source.bucket, key: transfer.source.key).size
        try await service.download(bucket: transfer.source.bucket, key: transfer.source.key, to: part) { received in
            Task { @MainActor in transfer.received = max(received, transfer.received) }
        }
        if manager.fileExists(atPath: target.path) { _ = try manager.replaceItemAt(target, withItemAt: part) }
        else { try manager.moveItem(at: part, to: target) }
    }
}

@MainActor enum Downloads {
    /// Asks where to save, then starts. One object gets a file name, several get a folder.
    static func ask(for objects: [ObjectLocation], app: AppModel, window: NSWindow? = NSApp.keyWindow) {
        guard let first = objects.first, let service = try? app.service(first.connection) else { return }
        if objects.count == 1 {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = fileName(first.key)
            panel.isExtensionHidden = false
            show(panel, on: window) { app.transfers.download(first, with: service, to: $0) }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download"
            panel.message = "Choose a folder for \(objects.count) objects."
            show(panel, on: window) { folder in
                var taken: Set<String> = []
                for object in objects {
                    let target = free(fileName(object.key), in: folder, taken: &taken)
                    app.transfers.download(object, with: service, to: target)
                }
            }
        }
    }

    private static func show(_ panel: NSSavePanel, on window: NSWindow?, _ done: @escaping @MainActor (URL) -> Void) {
        let finish: (NSApplication.ModalResponse) -> Void = { if $0 == .OK, let url = panel.url { done(url) } }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Keys may hold anything, so only the last part is used, and never "." or "..".
    static func fileName(_ key: String) -> String {
        let name = key.split(separator: "/").last.map(String.init) ?? ""
        return ["", ".", ".."].contains(name) ? "object" : name.replacingOccurrences(of: "\0", with: "")
    }

    /// Never replaces a file nobody was asked about.
    private static func free(_ name: String, in folder: URL, taken: inout Set<String>) -> URL {
        let base = (name as NSString).deletingPathExtension, ending = (name as NSString).pathExtension
        var candidate = name, number = 2
        while taken.contains(candidate.lowercased()) || FileManager.default.fileExists(atPath: folder.appending(path: candidate).path) {
            candidate = "\(base) \(number)" + (ending.isEmpty ? "" : ".\(ending)")
            number += 1
        }
        taken.insert(candidate.lowercased())
        return folder.appending(path: candidate)
    }
}

/// Running and finished downloads, at the bottom of the window.
struct TransferList: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let items = app.transfers.items
        if !items.isEmpty {
            VStack(spacing: 0) {
                Divider()
                ScrollView {
                    VStack(spacing: 8) { ForEach(items) { TransferRow(transfer: $0) } }.padding(12)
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

    var body: some View {
        HStack(spacing: 10) {
            Text(transfer.target.lastPathComponent).lineLimit(1).truncationMode(.middle)
            switch transfer.state {
            case .running:
                ProgressView(value: transfer.total.map { $0 == 0 ? 1 : Double(transfer.received) / Double($0) }).frame(minWidth: 80)
                    .accessibilityLabel("Downloading \(transfer.target.lastPathComponent)")
                Text(transfer.progressText).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                Button("Cancel") { app.transfers.cancel(transfer) }
            case .done:
                Text("Downloaded").foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([transfer.target]) }
                close
            case .failed(let error):
                Label(Explanation(error, connection: transfer.source.connection).title, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).lineLimit(1).help((error as? S3Problem)?.report ?? error.localizedDescription)
                Spacer()
                Button("Try again") {
                    app.transfers.dismiss(transfer)
                    if let service = try? app.service(transfer.source.connection) {
                        app.transfers.download(transfer.source, with: service, to: transfer.target)
                    }
                }
                close
            }
        }
        .controlSize(.small)
    }

    private var close: some View {
        Button("Dismiss", systemImage: "xmark") { app.transfers.dismiss(transfer) }.labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}
