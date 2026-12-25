import InsightCore
import Observation
import PreviewCore
import S3Core
import SwiftUI

/// One side of a comparison.
struct ComparePlace {
    var connection: S3Connection, service: S3Service, bucket: String, prefix: String

    init(_ target: BrowserModel.UploadTarget, prefix: String) { (connection, service, bucket, self.prefix) = (target.connection, target.service, target.bucket, prefix) }

    var folder: String { prefix.isEmpty ? bucket : "\(bucket)/\(prefix)" }
    var server: String { connection.cluster ?? connection.name }
    func location(_ key: String) -> ObjectLocation { ObjectLocation(connection: connection, bucket: bucket, key: prefix + key) }
}

/// Finds the differences between two folders, on one server or on two.
@MainActor @Observable
final class CompareModel {
    enum State { case choosing, loading, loaded(Comparison), failed(any Error, S3Connection) }

    private(set) var left: ComparePlace
    private(set) var right: ComparePlace?
    private(set) var state = State.choosing
    private(set) var count = 0
    var onlyDifferences = true
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ left: ComparePlace) { self.left = left }

    func compare(with place: ComparePlace) {
        right = place
        load()
    }

    func swap() {
        guard let right else { return }
        (left, self.right) = (right, left)
        load()
    }

    func stop() { task?.cancel() }

    func load() {
        guard let right else { return }
        task?.cancel()
        (state, count) = (.loading, 0)
        let left = left
        task = Task {
            async let first = objects(left)
            async let second = objects(right)
            do {
                let (first, second) = (await first, await second)
                let a: [S3Object], b: [S3Object]
                do { a = try first.get() } catch { if !Task.isCancelled { state = .failed(error, left.connection) }; return }
                do { b = try second.get() } catch { if !Task.isCancelled { state = .failed(error, right.connection) }; return }
                let result = await Task.detached { Comparison(a, prefix: left.prefix, b, prefix: right.prefix) }.value
                if !Task.isCancelled { state = .loaded(result) }
            }
        }
    }

    private func objects(_ place: ComparePlace) async -> Result<[S3Object], any Error> {
        let shared = Shared<[S3Object]>([])
        do {
            try await place.service.listAll(bucket: place.bucket, prefix: place.prefix) { [weak self] page in
                shared.change { $0 += page }
                await MainActor.run { self?.count += page.count }
            }
            return .success(shared.value)
        } catch { return .failure(error) }
    }
}

struct CompareView: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: CompareModel
    @State private var selection: String?
    @State private var asks = false

    var body: some View {
        VStack(spacing: 0) {
            switch model.state {
            case .choosing: PlacePicker(left: model.left) { model.compare(with: $0) }
            case .loading:
                VStack(spacing: 14) {
                    ProgressView().controlSize(.small)
                    Text("\(counted(model.count, "object")) found").foregroundStyle(.secondary).monospacedDigit()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let error, let connection): ErrorView(error, connection: connection) { if $0 == .tryAgain { model.load() } }
            case .loaded(let comparison): if let right = model.right { result(comparison, right) }
            }
        }
        // A copy that ended changed one of the two folders.
        .onChange(of: app.transfers.lastChange) {
            if let change = app.transfers.lastChange, case .loaded = model.state, [model.left, model.right].contains(where: { $0?.connection.id == change.connectionID && $0?.bucket == change.bucket }) { model.load() }
        }
    }

    private func result(_ comparison: Comparison, _ right: ComparePlace) -> some View {
        let missing = comparison.items.filter { $0.state == .onlyLeft }
        let rows = model.onlyDifferences ? comparison.items.filter { $0.state != .same } : comparison.items
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                side(model.left)
                Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("compared with")
                side(right)
                Spacer()
                Toggle("Only differences", isOn: $model.onlyDifferences)
                Button("Swap") { model.swap() }.help("Exchange the two sides")
            }
            .padding(16)
            Divider()
            if rows.isEmpty {
                StateView(title: "The folders are equal", text: "Both have the same \(counted(comparison.items.count, "object")).", symbol: "checkmark.circle") { EmptyView() }
            } else {
                Table(rows, selection: $selection) {
                    TableColumn("Key") { Text($0.id).font(.custom("RedHatMono-Regular", size: 12)).lineLimit(1).truncationMode(.middle).help($0.id) }.width(min: 160, ideal: 330)
                    TableColumn(model.left.bucket == right.bucket ? model.left.server : model.left.bucket) { Text($0.left.map { size($0.size) } ?? "None").foregroundStyle($0.left == nil ? .secondary : .primary).monospacedDigit() }.width(min: 70, ideal: 100)
                    TableColumn(model.left.bucket == right.bucket ? right.server : right.bucket) { Text($0.right.map { size($0.size) } ?? "None").foregroundStyle($0.right == nil ? .secondary : .primary).monospacedDigit() }.width(min: 70, ideal: 100)
                    TableColumn("Result") { label($0.state) }.width(min: 90, ideal: 110)
                }
                .alternatingRowBackgrounds(.disabled)
                .contextMenu(forSelectionType: String.self) { ids in
                    if let item = both(ids, comparison) { Button("Show differences") { show(item, right) } }
                } primaryAction: { ids in if let item = both(ids, comparison) { show(item, right) } }
            }
            Divider()
            HStack {
                Text(summary(comparison)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Show differences") { if let item = both(Set([selection].compactMap { $0 }), comparison) { show(item, right) } }
                    .disabled(both(Set([selection].compactMap { $0 }), comparison) == nil).help("Compare the lines of the selected object")
                Button(missing.isEmpty ? "Nothing to copy" : "Copy \(counted(missing.count, "missing object"))…") { asks = true }.disabled(missing.isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
        }
        .confirmationDialog("Copy \(counted(missing.count, "object")) to \(right.folder) on \(right.server)?", isPresented: $asks) {
            Button("Copy") { app.transfers.copy(missing.compactMap(\.left), from: model.left, to: right) }
        } message: {
            Text("\(size(missing.reduce(0) { $0 + ($1.left?.size ?? 0) })) in total. The data goes through this Mac. Objects that are different do not change. The app does not copy tags.")
        }
    }

    private func side(_ place: ComparePlace) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(place.folder).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(place.server).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .help("\(place.folder) on \(place.server)")
    }

    private func both(_ ids: Set<String>, _ comparison: Comparison) -> Comparison.Item? {
        ids.first.flatMap { id in comparison.items.first { $0.id == id } }.flatMap { $0.left != nil && $0.right != nil ? $0 : nil }
    }

    private func show(_ item: Comparison.Item, _ right: ComparePlace) { DiffView.open(model.left.location(item.id), right.location(item.id), app: app) }

    private func label(_ state: Comparison.State) -> some View {
        let (text, color) = switch state {
        case .onlyLeft: ("Only left", PF.info)
        case .onlyRight: ("Only right", PF.teal)
        case .different: ("Different", PF.warning)
        case .unsure: ("Not sure", PF.icon)
        case .same: ("Equal", PF.success)
        }
        return PFLabel(text: text, color: Color(nsColor: color))
            .help(state == .unsure ? "The sizes are equal, but the ETags do not show if the contents are equal. Show the differences to find out." : text)
    }

    private func summary(_ comparison: Comparison) -> String {
        [("only left", Comparison.State.onlyLeft), ("only right", .onlyRight), ("different", .different), ("not sure", .unsure), ("equal", .same)]
            .compactMap { name, state in comparison.count(state) == 0 ? nil : "\(comparison.count(state).formatted()) \(name)" }.joined(separator: ", ")
    }
}

/// Asks for the other folder.
private struct PlacePicker: View {
    @Environment(AppModel.self) private var app
    let left: ComparePlace
    let compare: (ComparePlace) -> Void
    @State private var connectionID: S3Connection.ID?
    @State private var bucket = ""
    @State private var prefix = ""
    @State private var buckets: [String] = []

    private var connection: S3Connection? { app.connection(connectionID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Compare \(left.folder) with").font(.title3)
            Form {
                Picker("Connection", selection: $connectionID) {
                    ForEach(app.groups, id: \.name) { group in
                        Section(group.name) { ForEach(group.connections) { Text($0.name).tag(Optional($0.id)) } }
                    }
                }
                if connection?.bucket == nil {
                    TextField("Bucket", text: $bucket, prompt: Text("Name"))
                    if !buckets.isEmpty {
                        Picker("Buckets of this connection", selection: $bucket) {
                            Text("Choose").tag("")
                            ForEach(buckets, id: \.self) { Text($0).tag($0) }
                        }
                    }
                }
                TextField("Folder", text: $prefix, prompt: Text("The whole bucket"))
            }
            .formStyle(.grouped).scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button("Compare") { start() }.keyboardShortcut(.defaultAction).disabled(connection == nil || chosenBucket.isEmpty)
            }
        }
        .padding(20)
        .onAppear {
            connectionID = left.connection.id
            prefix = left.prefix
        }
        .task(id: connectionID) {
            buckets = []
            guard let connection, connection.bucket == nil else { return }
            // Without the list, the user can still enter a name.
            let found = (try? await app.service(connection).buckets().map(\.name)) ?? []
            if !Task.isCancelled { buckets = Set(found + (connection.openedBuckets ?? [])).sorted() }
        }
    }

    private var chosenBucket: String { connection?.bucket ?? bucket.trimmingCharacters(in: .whitespaces) }

    private func start() {
        guard let connection, let service = try? app.service(connection) else { return }
        let folder = prefix.isEmpty || prefix.hasSuffix("/") ? prefix : prefix + "/"
        compare(ComparePlace(.init(connection: connection, service: service, bucket: chosenBucket, prefix: folder), prefix: folder))
    }
}

/// The lines that differ between two text objects.
struct DiffView: View {
    @Environment(AppModel.self) private var app
    let left: ObjectLocation, right: ObjectLocation
    private enum State { case loading, lines([LineDiff.Line]), note(String, String), failed(any Error, S3Connection) }
    @SwiftUI.State private var state = State.loading
    @SwiftUI.State private var attempt = 0

    static func open(_ left: ObjectLocation, _ right: ObjectLocation, app: AppModel) {
        ToolWindow.show(left.name == right.name ? "Compare \(left.name)" : "Compare \(left.name) and \(right.name)", app: app) { DiffView(left: left, right: right) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                name("minus", left, PF.dangerText)
                name("plus", right, PF.success)
                Spacer()
            }
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: attempt) { await load() }
    }

    private func name(_ symbol: String, _ place: ObjectLocation, _ color: NSColor) -> some View {
        Label("\(place.uri) on \(place.connection.cluster ?? place.connection.name)", systemImage: symbol).lineLimit(1).truncationMode(.middle).foregroundStyle(Color(nsColor: color)).help(place.uri)
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .loading: ProgressView().controlSize(.small)
        case .note(let title, let text): StateView(title: title, text: text) { EmptyView() }
        case .failed(let error, let connection): ErrorView(error, connection: connection) { if $0 == .tryAgain { attempt += 1 } }
        case .lines(let lines):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) { ForEach(Array(lines.enumerated()), id: \.offset) { row($0.element) } }
                    .textSelection(.enabled).padding(.vertical, 8)
            }
        }
    }

    private func row(_ line: LineDiff.Line) -> some View {
        let (sign, color): (String, NSColor?) = switch line.change { case .same: ("  ", nil); case .removed: ("− ", PF.danger); case .added: ("+ ", PF.success); case .skipped: ("", nil) }
        return Text(line.change == .skipped ? "\(line.text) equal \(line.text == "1" ? "line" : "lines")" : sign + line.text)
            .font(.custom("RedHatMono-Regular", size: 12)).foregroundStyle(line.change == .skipped ? .secondary : .primary)
            .padding(.horizontal, 16).padding(.vertical, line.change == .skipped ? 6 : 1.5).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.map { Color(nsColor: $0).opacity(0.16) } ?? .clear)
    }

    private static let limit = 1 << 20

    private func load() async {
        state = .loading
        var texts: [String] = []
        for place in [left, right] {
            do {
                let service = try app.service(place.connection), object = try await service.head(bucket: place.bucket, key: place.key)
                guard let data = try await ObjectReader.start(service, bucket: place.bucket, object, limit: Self.limit) else {
                    return state = .note("These files are too large", "The app compares the lines of files up to \(Int64(Self.limit).formatted(.byteCount(style: .binary))).")
                }
                guard let text = data.isEmpty ? "" : PlainText.decode(data, strict: true) else {
                    return state = .note("These are not text files", "The app can compare only the lines of text files.")
                }
                texts.append(text)
            } catch {
                if !Task.isCancelled { state = .failed(error, place.connection) }
                return
            }
        }
        let lines = await Task.detached { [texts] in LineDiff.lines(texts[0], texts[1]) }.value
        guard !Task.isCancelled else { return }
        guard let lines else { return state = .note("The files have too many differences", "Download both files to compare them in another app.") }
        state = lines.contains { $0.change != .same && $0.change != .skipped } ? .lines(lines) : .note("The files are equal", "Each line is the same.")
    }
}
