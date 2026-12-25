import InsightCore
import Observation
import PreviewCore
import S3Core
import SwiftUI

/// Looks for a text in all objects of a folder.
@MainActor @Observable
final class SearchModel {
    enum State { case form, listing, ask, running, done, stopped, full, failed(any Error) }
    struct Found: Identifiable { var id: String, matches: [TextPattern.Match] }

    static let matchLimit = 1000
    private static let askAbove: Int64 = 1_000_000_000

    let connection: S3Connection, bucket: String, prefix: String
    var text = ""
    var names = ""
    var isCaseSensitive = false
    var isExpression = false

    private(set) var state = State.form
    private(set) var found: [Found] = []
    private(set) var matchCount = 0
    private(set) var total = 0
    private(set) var finished = 0
    private(set) var bytes: Int64 = 0
    private(set) var readBytes: Int64 = 0
    /// Objects that the app did not read to the end, and why the first one.
    private(set) var failures = 0
    private(set) var firstFailure: (any Error)?
    private(set) var wrongExpression = false

    @ObservationIgnored private let service: S3Service
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var objects: [S3Object] = []
    @ObservationIgnored private var pattern: TextPattern?

    init(_ target: BrowserModel.UploadTarget, prefix: String) {
        (connection, service, bucket, self.prefix) = (target.connection, target.service, target.bucket, prefix)
    }

    var isActive: Bool { switch state { case .listing, .running: true; default: false } }

    func start() {
        stop()
        wrongExpression = false
        do { pattern = try TextPattern(text, isExpression: isExpression, isCaseSensitive: isCaseSensitive) } catch { return wrongExpression = true }
        (state, found, matchCount, total, finished, bytes, readBytes, failures, firstFailure) = (.listing, [], 0, 0, 0, 0, 0, 0, nil)
        let names = names.trimmingCharacters(in: .whitespaces)
        task = Task {
            let shared = Shared<[S3Object]>([])
            do {
                try await service.listAll(bucket: bucket, prefix: prefix) { [weak self] page in
                    let count = shared.change { all in
                        all += page.filter { $0.size > 0 && Self.canHoldText($0.key) && (names.isEmpty || $0.key.localizedCaseInsensitiveContains(names)) }
                        return all.count
                    }
                    await MainActor.run { self?.total = count }
                }
                objects = shared.value
                bytes = objects.reduce(0) { $0 + $1.size }
                if bytes > Self.askAbove { state = .ask } else { await search() }
            } catch { end(error) }
        }
    }

    func searchAnyway() { task = Task { await search() } }
    func stop() { task?.cancel() }

    /// By the name only. The app looks at the first bytes of the others.
    private nonisolated static func canHoldText(_ key: String) -> Bool {
        let type = FileType.detect(name: key)
        return type.isGuess || type.kind.isText
    }

    private func end(_ error: any Error) { state = Task.isCancelled || error is CancellationError ? .stopped : .failed(error) }

    private func search() async {
        guard let pattern else { return }
        state = .running
        let service = service, bucket = bucket
        await withTaskGroup(of: (S3Object, Result<[TextPattern.Match]?, any Error>).self) { group in
            var next = objects.makeIterator(), running = 0
            func add() {
                guard let object = next.next() else { return }
                running += 1
                group.addTask {
                    do { return (object, .success(try await pattern.matches(in: object, bucket: bucket, service, limit: Self.matchLimit))) } catch { return (object, .failure(error)) }
                }
            }
            for _ in 0..<4 { add() }
            while running > 0, let (object, result) = await group.next() {
                running -= 1
                if Task.isCancelled { break }
                finished += 1
                readBytes += object.size
                switch result {
                case .success(let matches):
                    let kept = Array((matches ?? []).prefix(Self.matchLimit - matchCount))
                    matchCount += kept.count
                    if !kept.isEmpty { found.append(Found(id: object.key, matches: kept)) }
                case .failure(let error):
                    failures += 1
                    if firstFailure == nil { firstFailure = error }
                }
                if matchCount >= Self.matchLimit { break }
                add()
            }
            group.cancelAll()
        }
        found.sort { $0.id < $1.id }
        state = Task.isCancelled ? .stopped : matchCount >= Self.matchLimit ? .full : .done
    }
}

struct SearchView: View {
    @Bindable var model: SearchModel
    let browser: BrowserModel
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            form.padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let status {
                Divider()
                HStack {
                    Text(status).monospacedDigit()
                    if let error = model.firstFailure {
                        Label("The app did not read \(counted(model.failures, "object"))", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                            .help(Explanation.reason(error, connection: model.connection))
                    }
                    Spacer()
                }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).frame(minHeight: PF.barHeight)
            }
        }
        .onAppear { isTyping = true }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Text", text: $model.text, prompt: Text("Text to find")).textFieldStyle(.roundedBorder).focused($isTyping).onSubmit(start)
                TextField("Names", text: $model.names, prompt: Text("Only names that contain")).textFieldStyle(.roundedBorder).frame(width: 190).onSubmit(start)
                if model.isActive { Button("Stop") { model.stop() } } else {
                    Button("Search", action: start).buttonStyle(PFButtonStyle(isPrimary: true)).disabled(model.text.isEmpty)
                }
            }
            HStack(spacing: 18) {
                Toggle("Uppercase and lowercase are different", isOn: $model.isCaseSensitive)
                Toggle("Regular expression", isOn: $model.isExpression)
                if model.wrongExpression { Text("This regular expression has a mistake.").foregroundStyle(.red) }
            }
            .disabled(model.isActive)
        }
    }

    private func start() { if !model.text.isEmpty, !model.isActive { model.start() } }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .form:
            StateView(title: "Search in \(model.prefix.isEmpty ? model.bucket : model.prefix)", text: "The app downloads each text file in this folder and below it, also if it is a .gz file. It keeps nothing on the disk.", symbol: "text.magnifyingglass") { EmptyView() }
        case .listing: ProgressView().controlSize(.small)
        case .ask:
            StateView(title: "Download \(size(model.bytes)) for this search?", text: "The app must read \(counted(model.total, "object")). To read less, search in a smaller folder or enter a part of the name.") {
                Button("Search") { model.searchAnyway() }.buttonStyle(PFButtonStyle(isPrimary: true))
            }
        case .failed(let error): ErrorView(error, connection: model.connection) { if $0 == .tryAgain { model.start() } }
        default:
            if model.found.isEmpty {
                if model.isActive { ProgressView().controlSize(.small) } else {
                    StateView(title: model.total == 0 ? "There are no text files to search" : "No matches", text: model.total == 0 ? "The names in this folder are not those of text files." : "The app searched \(counted(model.finished, "object")).", symbol: "magnifyingglass") { EmptyView() }
                }
            } else { results }
        }
    }

    private var results: some View {
        List {
            ForEach(model.found) { object in
                Section {
                    ForEach(object.matches, id: \.line) { match in
                        Button { open(object.id, match.line) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(match.line.formatted()).foregroundStyle(.secondary).frame(minWidth: 52, alignment: .trailing)
                                Text(marked(match)).lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                            .font(.custom("RedHatMono-Regular", size: 12)).contentShape(.rect)
                        }
                        .buttonStyle(.plain).help("Open this line in the preview")
                    }
                } header: {
                    HStack {
                        Text(object.id).lineLimit(1).truncationMode(.middle).help(object.id)
                        Spacer()
                        Text(counted(object.matches.count, "line")).foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
            }
        }
        .listStyle(.inset).alternatingRowBackgrounds(.disabled)
    }

    private func marked(_ match: TextPattern.Match) -> AttributedString {
        var text = AttributedString(match.text)
        let start = text.index(text.startIndex, offsetByCharacters: match.range.lowerBound), end = text.index(text.startIndex, offsetByCharacters: match.range.upperBound)
        text[start..<end].backgroundColor = Color(nsColor: PF.warning).opacity(0.4)
        return text
    }

    private func open(_ key: String, _ line: Int) {
        PreviewPanel.shared.show(ObjectLocation(connection: model.connection, bucket: model.bucket, key: key), in: browser, line: line)
    }

    private var status: String? {
        let matches = "\(counted(model.matchCount, "matching line")) in \(counted(model.found.count, "object"))"
        let progress = "\(model.finished.formatted()) of \(model.total.formatted()) objects are complete, \(size(model.readBytes))"
        return switch model.state {
        case .form, .ask, .failed: nil
        case .listing: "\(counted(model.total, "text file")) found"
        case .running: "\(matches). \(progress)."
        case .done: "\(matches). The search is complete."
        case .stopped: "\(matches). You stopped the search. \(progress)."
        case .full: "The search stopped after \(SearchModel.matchLimit.formatted()) matches. \(progress)."
        }
    }
}
