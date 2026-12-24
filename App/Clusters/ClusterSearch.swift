import KubeCore
import Observation
import S3Core
import SwiftUI

/// Searches one cluster and adds what the user picks.
@MainActor @Observable
final class ClusterSearch: Identifiable {
    let session: ClusterSession
    private(set) var report = ClusterReport()
    var chosen: Set<FoundConnection.ID> = []
    /// Typed by the user, for services without a Route.
    var typedEndpoints: [BucketHost: String] = [:]
    /// Why a chosen connection couldn't be added.
    private(set) var problems: [FoundConnection.ID: String] = [:]
    private(set) var isAdding = false
    private(set) var projectProblem: String?
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var discovery: Discovery?
    @ObservationIgnored private var client: KubeClient?

    init(_ cluster: SavedCluster, app: AppModel) {
        session = ClusterSession(cluster)
        self.app = app
    }

    func start() {
        session.run { [weak self] client in
            guard let self else { return }
            report = ClusterReport()
            self.client = client
            let discovery = Discovery(client) { [self] report in Task { @MainActor in self.show(report) } }
            self.discovery = discovery
            show(try await discovery.run())
            session.finishedSearch(found: report.connections.count)
            if app.cluster(session.cluster.id) != nil { saveCluster() }
        }
    }

    /// Updates may arrive out of order, and the last one must win.
    private func show(_ new: ClusterReport) {
        if report.isFinished, !new.isFinished { return }
        report = new
    }

    /// Saves the cluster. Connections that already open one of its claims get their source, so their keys can be refreshed.
    func saveCluster() {
        app.save(session.cluster)
        for found in report.connections {
            guard var connection = earlier(found) else { continue }
            connection.showsInFinder = connection.isInFinder
            connection.source = source(found)
            try? app.save(connection)
        }
    }

    /// A connection for the same claim that was added without this cluster, or before the cluster was removed.
    private func earlier(_ found: FoundConnection) -> S3Connection? {
        guard found.kind == .claim, let bucket = found.bucket, let endpoint = endpoint(found.host) else { return nil }
        return app.connections.first {
            app.source(of: $0) == nil && $0.cluster == session.cluster.name && $0.bucket == bucket && $0.endpoint.host() == endpoint.host() && $0.port == (endpoint.port ?? (endpoint.scheme == "http" ? 80 : 443))
        }
    }

    /// Nothing new to add, but remembering the cluster lets the connections already here refresh their keys.
    var canSaveClusterOnly: Bool { report.isFinished && app.cluster(session.cluster.id) == nil && report.connections.contains { earlier($0) != nil } }

    private func source(_ found: FoundConnection) -> ClusterSource {
        ClusterSource(clusterID: session.cluster.id, item: found.id, secret: found.secret, namespace: found.namespace)
    }

    func isAdded(_ found: FoundConnection) -> Bool {
        app.connections.contains { $0.source?.clusterID == session.cluster.id && $0.source?.item == found.id } || earlier(found) != nil
    }
    func canChoose(_ found: FoundConnection) -> Bool { found.state == .ready && !isAdded(found) }

    func endpoint(_ host: BucketHost?) -> URL? {
        guard let host else { return nil }
        if let typed = typedEndpoints[host] { return typed.isEmpty ? nil : S3Connection.endpoint(from: typed) }
        return switch report.endpoints[host] {
        case .known(let url): url
        case .suggested(let url, _): url
        case .notExposed, nil: nil
        }
    }

    var chosenConnections: [FoundConnection] { report.connections.filter { chosen.contains($0.id) && canChoose($0) } }
    var needsEndpoint: Bool { chosenConnections.contains { endpoint($0.host) == nil } }

    func look(in project: String) {
        guard let discovery else { return }
        projectProblem = nil
        Task {
            do {
                let before = report.connections.count
                if try await !discovery.look(in: project) { projectProblem = "You cannot list claims in \(project), or the project does not exist." }
                else if report.connections.count == before { projectProblem = "\(project) has no claims that you do not see here." }
            } catch { projectProblem = ClusterExplanation(error, session: session).title }
        }
    }

    /// Reads the Secret of each chosen connection and saves it. Returns the first one when all worked.
    func add() async -> S3Connection.ID? {
        guard let client else { return nil }
        isAdding = true
        defer { isAdding = false }
        problems = [:]
        var first: S3Connection.ID?
        for found in chosenConnections {
            guard let endpoint = endpoint(found.host) else { continue }
            do {
                let keys = try await Discovery.keys(secret: found.secret, namespace: found.namespace, on: client)
                let twins = report.connections.filter { $0.name == found.name }.count > 1
                var connection = S3Connection(
                    name: twins ? "\(found.name) (\(found.namespace))" : found.name, cluster: session.cluster.name, endpoint: endpoint,
                    region: found.region ?? "us-east-1", accessKey: keys.access, secretKey: keys.secret, bucket: found.bucket)
                connection.source = source(found)
                connection.showsInFinder = false
                if app.cluster(session.cluster.id) == nil { saveCluster() }
                try app.save(connection)
                chosen.remove(found.id)
                first = first ?? connection.id
            } catch { problems[found.id] = ClusterExplanation(error, session: session).title }
        }
        return problems.isEmpty ? first : nil
    }
}

struct ClusterSearchView: View {
    @Bindable var search: ClusterSearch
    var position: String?
    let cancel: () -> Void
    var chooseFile: (() -> Void)?
    var newConnection: (() -> Void)?
    var anotherCluster: (() -> Void)?
    @State private var project = ""

    private var report: ClusterReport { search.report }

    var body: some View {
        ClusterSessionView(session: search.session, working: "Connecting to \(search.session.cluster.name)", showsContentEarly: !report.connections.isEmpty,
                           cancel: cancel, chooseFile: chooseFile, newConnection: newConnection) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Choose connections from \(search.session.cluster.name)").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if let position { Text(position).foregroundStyle(.secondary) }
                    }
                    HStack(spacing: 6) {
                        Text(summary).foregroundStyle(.secondary)
                        if !report.isFinished { ProgressView().controlSize(.mini).accessibilityLabel("Still searching") }
                    }
                }
                if report.connections.isEmpty {
                    StateView(title: "No bucket claims found", text: "ODF is there, but no claims or accounts are visible to \(user). Name a project to look in, or use the details of an S3 server.") {
                        if let anotherCluster { Button("Choose another cluster", action: anotherCluster) }
                        if let newConnection { Button("New S3 connection", action: newConnection) }
                    }
                } else {
                    table
                }
                notes
            }
            .padding([.horizontal, .top], 24)
        }
    }

    private var user: String { report.user.isEmpty ? search.session.cluster.user : report.user }
    private var summary: String { "Connected as \(user). " + (report.version.map { "OpenShift Data Foundation \($0) found." } ?? "OpenShift Data Foundation found.") }

    private var table: some View {
        Table(report.connections) {
            TableColumn("Connection") { found in
                Toggle(isOn: Binding(get: { search.chosen.contains(found.id) && search.canChoose(found) },
                                     set: { if $0 { search.chosen.insert(found.id) } else { search.chosen.remove(found.id) } })) {
                    Text(found.name).fontWeight(found.kind == .mcgAccount ? .semibold : .regular)
                }
                .toggleStyle(.checkbox).disabled(!search.canChoose(found) || search.isAdding).help(found.name)
            }
            .width(min: 160, ideal: 250)
            TableColumn("Namespace") { Text($0.namespace) }.width(min: 90, ideal: 140)
            TableColumn("Access") { found in
                let (text, isProblem) = access(found)
                Text(text).foregroundStyle(isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).help(text)
            }
            .width(min: 140, ideal: 220)
        }
        .frame(minHeight: 150)
    }

    private func access(_ found: FoundConnection) -> (String, Bool) {
        if let problem = search.problems[found.id] { return (problem, true) }
        if search.isAdded(found) { return ("Already added", false) }
        switch found.state {
        case .checking: return ("Checking", false)
        case .ready:
            let service = found.isRGW ? "RGW" : "MCG"
            return (found.bucket != nil ? "One bucket, \(service)" : found.kind == .mcgAccount ? "All MCG buckets" : "This user’s RGW buckets", false)
        case .notBound(let phase): return ("Claim is still \(phase.lowercased())", true)
        case .denied(let permission): return (permission.resource == "secrets" ? "You cannot read this secret" : "You cannot read its \(permission.resource)", true)
        case .incomplete(let reason): return (reason, true)
        }
    }

    @ViewBuilder private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if report.isFinished, !report.allMissing.isEmpty { missing }
                ForEach(hosts, id: \.self) { endpoint($0) }
                if report.missing.contains(where: { $0.resource == "objectbucketclaims" }) { anotherProject }
                Text("System accounts are hidden. Chosen buckets are saved as normal S3 connections, with their keys in the macOS Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(minHeight: 120, maxHeight: 210)
    }

    private var missing: some View {
        let all = report.allMissing, places = Dictionary(grouping: all, by: \.action).sorted { $0.key < $1.key }
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("You do not have all necessary permissions.").fontWeight(.semibold)
                ForEach(places, id: \.key) { action, permissions in
                    let names = Set(permissions.map { $0.namespace ?? "all namespaces" }).sorted()
                    Text("\(Text(action).monospaced()) in \(names.prefix(4).joined(separator: ", "))\(names.count > 4 ? " and \(names.count - 4) more" : "")")
                }
            }
            Spacer()
            Button("Copy request") { Clipboard.copy(Permission.request(all, user: user, server: search.session.cluster.server)) }
                .help("Copies a message for an administrator")
        }
        .font(.callout).padding(12).background(.red.opacity(0.12), in: .rect(cornerRadius: 8))
    }

    /// The services behind the connections that can be added.
    private var hosts: [BucketHost] {
        var seen: Set<BucketHost> = []
        return report.connections.filter { search.canChoose($0) }.compactMap(\.host).filter { report.endpoints[$0] != nil && seen.insert($0).inserted }
    }

    private func endpoint(_ host: BucketHost) -> some View {
        let isRGW = report.connections.first { $0.host == host }?.isRGW == true
        return DetailBox {
            VStack(alignment: .leading, spacing: 5) {
                switch report.endpoints[host] {
                case .known(let url):
                    Text(isRGW ? "Endpoint, RGW" : "Endpoint").fontWeight(.semibold)
                    Text(url.absoluteString).monospaced().textSelection(.enabled)
                    if case .service = host { Text("The address in the claims works only in the cluster. The app uses this Route.").foregroundStyle(.secondary) }
                case .suggested(let url, _):
                    Text(isRGW ? "Endpoint, RGW" : "Endpoint").fontWeight(.semibold)
                    field(host, suggestion: url?.absoluteString ?? "")
                    Text(url == nil ? "You cannot read the cluster’s Routes. Ask an administrator for the external S3 address."
                         : "You cannot read the cluster’s Routes, so this is the usual address for ODF. Change it if your administrator gave you another.").foregroundStyle(.secondary)
                case .notExposed:
                    Text("\(search.session.cluster.name) does not make \(isRGW ? "RGW" : "S3") available outside the cluster").fontWeight(.semibold)
                    field(host, suggestion: "")
                    Text("No Route leads to this service. If there is another way to reach it, enter its address.").foregroundStyle(.secondary)
                case nil: EmptyView()
                }
            }
        }
    }

    private func field(_ host: BucketHost, suggestion: String) -> some View {
        TextField("Endpoint", text: Binding(get: { search.typedEndpoints[host] ?? suggestion }, set: { search.typedEndpoints[host] = $0 }), prompt: Text(verbatim: "https://s3.example.com"))
            .textFieldStyle(.roundedBorder).monospaced()
    }

    private var anotherProject: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField("Project", text: $project, prompt: Text("Look in another project")).textFieldStyle(.roundedBorder).frame(width: 220).onSubmit(look)
                Button("Look", action: look).disabled(project.wholeMatch(of: /[a-z0-9]([-a-z0-9]*[a-z0-9])?/) == nil)
            }
            if let problem = search.projectProblem { Text(problem).font(.callout).foregroundStyle(.red) }
        }
    }

    private func look() { if project.wholeMatch(of: /[a-z0-9]([-a-z0-9]*[a-z0-9])?/) != nil { search.look(in: project) } }
}

/// Finds more buckets on a cluster that was added before.
struct FindBucketsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search: ClusterSearch
    private let app: AppModel

    init(cluster: SavedCluster, app: AppModel) {
        self.app = app
        _search = State(initialValue: ClusterSearch(cluster, app: app))
    }

    var body: some View {
        VStack(spacing: 0) {
            ClusterSearchView(search: search, cancel: { dismiss() }, chooseFile: { search.session.chooseFile(app) }).frame(maxHeight: .infinity)
            SearchButtons(search: search, cancel: { dismiss() }) { _ in dismiss() }
        }
        .frame(width: 720, height: 600)
        .onAppear { search.start() }
        .onDisappear { search.session.stop() }
    }
}

struct SearchButtons: View {
    let search: ClusterSearch
    var skip: (() -> Void)?
    let cancel: () -> Void
    /// Nil when only the cluster was saved.
    let added: (S3Connection.ID?) -> Void

    /// Certificate and command questions bring their own buttons.
    private var isAsking: Bool {
        switch search.session.phase {
        case .certificate, .command: true
        default: false
        }
    }

    var body: some View {
        if !isAsking { buttons }
    }

    private var buttons: some View {
        let count = search.chosenConnections.count
        return VStack(spacing: 0) {
            Divider()
            HStack {
                if search.needsEndpoint { Text("Enter the endpoint above first").foregroundStyle(.secondary) }
                Spacer()
                if search.isAdding { ProgressView().controlSize(.small) }
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                if let skip { Button("Skip this cluster", action: skip) }
                if count == 0, search.canSaveClusterOnly {
                    Button("Save cluster") {
                        search.saveCluster()
                        added(nil)
                    }
                    .keyboardShortcut(.defaultAction).help("Remembers the cluster, so the connections you already have can refresh their keys")
                } else if !search.report.connections.isEmpty {
                    Button(count == 0 ? "Add connections" : "Add \(count) \(count == 1 ? "connection" : "connections")") {
                        Task { if let first = await search.add() { added(first) } }
                    }
                    .keyboardShortcut(.defaultAction).disabled(count == 0 || search.needsEndpoint || search.isAdding)
                }
            }
            .padding(16)
        }
    }
}
