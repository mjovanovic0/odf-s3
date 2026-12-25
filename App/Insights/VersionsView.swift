import InsightCore
import Observation
import S3Core
import SwiftUI

/// All versions in one folder.
@MainActor @Observable
final class VersionsModel {
    enum State { case loading, notKept, loaded(VersionHistory), failed(any Error) }
    /// More would use too much memory, and nobody can look through them.
    nonisolated static let limit = 200_000
    struct TooMany: Error {}

    private(set) var state = State.loading
    private(set) var count = 0
    /// With "Suspended", a new object replaces the last one, so a restore can lose data.
    private(set) var canRestore = false
    /// The position in the moments of the history.
    var position = 0.0

    func load(_ service: S3Service, bucket: String, prefix: String) async {
        let isAtEnd = moment == nil || moment == history?.moments.last, before = moment
        if case .loaded = state {} else { state = .loading }
        count = 0
        do {
            guard let status = try await service.versioning(bucket: bucket) else { return state = .notKept }
            canRestore = status == "Enabled"
            let shared = Shared<[S3Version]>([])
            try await service.listVersions(bucket: bucket, prefix: prefix) { [weak self] page in
                let count = shared.change { $0 += page; return $0.count }
                if count > Self.limit { throw TooMany() }
                await MainActor.run { self?.count = count }
            }
            let history = await Task.detached { VersionHistory(shared.value) }.value
            try Task.checkCancellation()
            position = Double((isAtEnd ? nil : history.moments.lastIndex { $0 <= before! }) ?? max(0, history.moments.count - 1))
            state = .loaded(history)
        } catch { if !Task.isCancelled { state = .failed(error) } }
    }

    private var history: VersionHistory? { if case .loaded(let history) = state { history } else { nil } }

    var moment: Date? {
        guard let moments = history?.moments, !moments.isEmpty else { return nil }
        return moments[min(moments.count - 1, max(0, Int(position.rounded())))]
    }
}

/// The open folder as it was at another time.
struct VersionsView: View {
    @Environment(AppModel.self) private var app
    let browser: BrowserModel, connection: S3Connection, bucket: String, prefix: String
    @State private var model = VersionsModel()
    @State private var selection: Set<String> = []
    @State private var asks = false
    @State private var attempt = 0

    private struct Place: Equatable { var connection: S3Connection, bucket: String, prefix: String, attempt: Int }

    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: Place(connection: connection, bucket: bucket, prefix: prefix, attempt: attempt)) {
                guard let service = try? app.service(connection) else { return }
                await model.load(service, bucket: bucket, prefix: prefix)
            }
            .onChange(of: app.transfers.lastChange) { if app.transfers.lastChange?.bucket == bucket { attempt += 1 } }
            #if DEBUG
            .onChange(of: DemoScript.versions) { _, wanted in
                guard let wanted else { return }
                (model.position, selection) = (wanted.position, wanted.selection)
                asks = wanted.asks
            }
            #endif
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            VStack(spacing: 14) {
                ProgressView().controlSize(.small)
                if model.count > 0 { Text("\(counted(model.count, "version")) found").foregroundStyle(.secondary).monospacedDigit() }
            }
        case .notKept:
            StateView(title: "This bucket does not keep old versions", text: "An administrator of the bucket can turn on versioning. From then on, you can see older states here.", symbol: "clock.arrow.circlepath") { EmptyView() }
        case .failed(let error):
            if error is VersionsModel.TooMany {
                StateView(title: "This folder has too many versions", text: "The app shows at most \(VersionsModel.limit.formatted()) versions. Open a smaller folder.") { EmptyView() }
            } else { ErrorView(error, connection: connection) { if $0 == .tryAgain { attempt += 1 } } }
        case .loaded(let history):
            if let moment = model.moment { timeline(history, moment) } else {
                StateView(title: "There are no versions here", text: "This folder did not have objects since the bucket keeps versions.", symbol: "clock.arrow.circlepath") { EmptyView() }
            }
        }
    }

    private func timeline(_ history: VersionHistory, _ moment: Date) -> some View {
        let rows = history.objects(at: moment), chosen = rows.filter { selection.contains($0.id) }, old = chosen.filter { $0.change != .none }
        let isNow = moment == history.moments.last
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text(history.moments[0].formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                if history.moments.count > 1 {
                    Slider(value: $model.position, in: 0...Double(history.moments.count - 1), step: 1) { Text("Time") }.labelsHidden()
                        .accessibilityValue(moment.formatted(date: .long, time: .shortened))
                } else { Spacer() }
                Text(isNow ? "Now" : moment.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())).font(.headline).monospacedDigit().frame(minWidth: 210, alignment: .trailing)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            Table(rows, selection: $selection) {
                TableColumn("Name") { Text(String($0.id.dropFirst(prefix.count))).lineLimit(1).truncationMode(.middle).help($0.id) }.width(min: 120, ideal: 210)
                TableColumn("Size") { Text(size($0.version.size)).monospacedDigit() }.width(min: 60, ideal: 70)
                TableColumn("Stored") { Text($0.version.modified.formatted(date: .abbreviated, time: .shortened)).monospacedDigit() }.width(min: 100, ideal: 150)
                TableColumn("Change since then") { row in
                    switch row.change {
                    case .none: Text("None").foregroundStyle(.secondary)
                    case .changed: PFLabel(text: "Changed", color: Color(nsColor: PF.warning))
                    case .deleted: PFLabel(text: "Deleted", color: Color(nsColor: PF.danger))
                    }
                }
                .width(min: 110, ideal: 130)
            }
            .alternatingRowBackgrounds(.disabled).scrollContentBackground(.hidden)
            .overlay { if rows.isEmpty { Text("The folder was empty at this time").foregroundStyle(.secondary) } }
            Divider()
            HStack {
                Text(isNow ? "Move the slider to see an older state" : "\(counted(rows.count, "object")) at this time").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Download") { if let row = chosen.first { download(row) } }.disabled(chosen.count != 1).help("Save the selected version on this Mac")
                Button("Restore…") { asks = true }.disabled(old.isEmpty || !model.canRestore)
                    .help(model.canRestore ? "Store the selected old versions again" : "This bucket stopped keeping versions, so a restore can replace the newest object")
            }
            .padding(.horizontal, 20).padding(.vertical, 8)
        }
        .confirmationDialog(old.count == 1 ? "Restore \(String(old[0].id.dropFirst(prefix.count))) from \(moment.formatted(date: .long, time: .omitted))?" : "Restore \(counted(old.count, "object")) from \(moment.formatted(date: .long, time: .omitted))?",
                            isPresented: $asks) {
            Button("Restore") { restore(old) }
        } message: { Text(question(old)) }
    }

    private func question(_ rows: [VersionHistory.Item]) -> String {
        let end = "The app stores the old version again as the newest one. The versions that are there stay."
        guard rows.count == 1, let date = rows[0].changed?.formatted(date: .long, time: .shortened) else { return end }
        return (rows[0].change == .deleted ? "Someone deleted or changed this object on \(date). " : "Someone changed this object on \(date). ") + end
    }

    private func restore(_ rows: [VersionHistory.Item]) {
        guard let service = try? app.service(connection) else { return }
        app.transfers.restore(rows.map(\.version), from: ChosenRows(connection: connection, service: service, bucket: bucket, prefix: prefix, objects: [], folders: []))
    }

    private func download(_ row: VersionHistory.Item) {
        Downloads.ask(for: ObjectLocation(connection: connection, bucket: bucket, key: row.id), versionID: row.version.versionID, app: app)
    }
}
