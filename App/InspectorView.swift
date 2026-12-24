import PreviewCore
import S3Core
import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel
    /// In Columns, the last column shows the same details.
    var isColumn = false
    @State private var model = PreviewModel(isSmall: true)
    @State private var tags: Result<[String: String], any Error>?

    private struct TagRequest: Equatable { var location: ObjectLocation?, changes: Int }

    private var location: ObjectLocation? {
        guard isColumn || browser.showsInspector, browser.selection.count == 1, let key = browser.selectedObjects.first?.key else { return nil }
        return browser.location(key)
    }

    var body: some View {
        Group {
            if let location, let listed = browser.selectedObjects.first {
                ScrollView { details(location, listed).padding(16).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                Text(browser.selection.count > 1 ? "\(browser.selection.count.formatted()) items selected" : "Select an object to see its details")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: location, initial: true) { model.show(location, app: app) }
        .onDisappear { model.close() }
        .task(id: TagRequest(location: location, changes: app.tagChanges)) {
            tags = nil
            guard let location else { return }
            do {
                // Arrow keys can pass over many objects.
                try await Task.sleep(for: .milliseconds(200))
                let found = try await app.service(location.connection).tags(bucket: location.bucket, key: location.key)
                try Task.checkCancellation()
                tags = .success(found)
            } catch { if !Task.isCancelled { tags = .failure(error) } }
        }
    }

    private func details(_ location: ObjectLocation, _ listed: S3Object) -> some View {
        let object = model.object ?? listed, isKnown = model.object != nil
        return VStack(alignment: .leading, spacing: 14) {
            Text(location.name).font(.headline).textSelection(.enabled)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                line("Type", isKnown ? object.contentType ?? "Not reported" : "")
                line("Size", "\(object.size.formatted()) \(object.size == 1 ? "byte" : "bytes")")
                line("Modified", object.modified?.formatted(date: .abbreviated, time: .standard) ?? "")
                line("Storage class", object.storageClass ?? "")
                line("ETag", object.etag?.trimmingCharacters(in: ["\""]) ?? "Not reported", isCode: true)
                line("Encryption", isKnown ? object.encryption ?? "Not reported" : "")
                if let encoding = object.contentEncoding, !encoding.isEmpty { line("Encoding", encoding) }
                if let version = object.versionID, version != "null" { line("Version", version, isCode: true) }
                ForEach(object.metadata.sorted { $0.key < $1.key }, id: \.key) { line($0.key, $0.value) }
            }
            HStack {
                Text("Tags").font(.headline)
                Spacer()
                Button("Edit tags") { browser.editTags(location) }.controlSize(.small)
            }
            switch tags {
            case nil: ProgressView().controlSize(.small)
            case .success(let tags) where tags.isEmpty: Text("No tags").font(.callout).foregroundStyle(.secondary)
            case .success(let tags):
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(tags.sorted { $0.key < $1.key }, id: \.key) { line($0.key, $0.value) }
                }
            case .failure(let error): Text(Explanation.reason(error, connection: location.connection)).font(.callout).foregroundStyle(.secondary)
            }
            Text("Preview").font(.headline)
            preview(location)
            HStack {
                Button("Copy key") { Clipboard.copy(location.key) }
                Button("Copy S3 URI") { Clipboard.copy(location.uri) }
            }
        }
    }

    private func line(_ label: String, _ value: String, isCode: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).lineLimit(1)
            if isCode { CodeLabel(text: value) } else { Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }
        .font(.callout)
    }

    @ViewBuilder private func preview(_ location: ObjectLocation) -> some View {
        switch model.content {
        case .loading, .downloading: ProgressView().controlSize(.small)
        case .text(let text): snippet(text.formatted ?? text.raw, text.kind)
        case .markdown(let source): snippet(source, .markdown)
        case .table(let rows, _): snippet(rows.prefix(30).map { $0.joined(separator: "  ") }.joined(separator: "\n"), .text)
        case .quickLook(let url):
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 220).clipShape(.rect(cornerRadius: 8)).accessibilityLabel("Preview of \(location.name)")
            }
        case .failed(let error):
            let explanation = Explanation(error, connection: location.connection)
            DetailBox {
                VStack(alignment: .leading, spacing: 6) {
                    Text(explanation.title).fontWeight(.medium)
                    if let detail = explanation.detail { Text(detail).font(.caption.monospaced()) }
                    HStack {
                        Button("Try again") { model.reload() }
                        if let report = explanation.report { Button("Copy details") { Clipboard.copy(report) } }
                    }
                    .controlSize(.small)
                }
            }
        default: Button("Open preview") { browser.preview() }
        }
    }

    private func snippet(_ text: String, _ kind: FileKind) -> some View {
        let lines = text.split(separator: "\n", maxSplits: 24, omittingEmptySubsequences: false).prefix(24).map { $0.prefix(200) }
        return DetailBox {
            Text(text.isEmpty ? "This file is empty" : lines.joined(separator: "\n"))
                .font(.caption.monospaced()).textSelection(.enabled).accessibilityLabel("First lines of the file")
        }
    }
}

/// Wraps between any two characters. `Text` would add hyphens that aren't part of the value.
private struct CodeLabel: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize - 1, weight: .regular)
        label.lineBreakMode = .byCharWrapping
        label.isSelectable = true
        return label
    }

    func updateNSView(_ label: NSTextField, context: Context) { label.stringValue = text }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView label: NSTextField, context: Context) -> CGSize? {
        let width = max(60, min(proposal.width ?? 180, 1000))
        label.preferredMaxLayoutWidth = width
        return CGSize(width: width, height: label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height ?? 16)
    }
}
