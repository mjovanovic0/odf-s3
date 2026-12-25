import AssistantCore
import CryptoKit
import FileProvider
import KubeCore
import Observation
import S3Core
import SwiftUI

/// What all windows share: saved connections, their S3 clients, the request log and transfers.
@MainActor @Observable
final class AppModel {
    enum SettingsTab { case general, connections, clusters, finder, assistants }

    private(set) var connections: [S3Connection] = []
    private(set) var storeProblem: String?
    private(set) var log: [RequestLogEntry] = []
    var settingsTab = SettingsTab.general
    /// The connection shown in Settings.
    var editedConnection: S3Connection.ID?
    private(set) var clusters: [SavedCluster] = []
    var editedCluster: SavedCluster.ID?
    let transfers = Transfers()
    let follows = Follows()
    /// Counts saved tags, so that inspectors read them again.
    var tagChanges = 0
    let finder = FinderLocations()
    /// What AI assistants can read.
    private(set) var assistants = AssistantAccess()
    private(set) var assistantProblem: String?
    private var assistantRequests: [RequestLogEntry] = []

    @ObservationIgnored private let store: any ConnectionStoring
    @ObservationIgnored private var services: [S3Connection.ID: S3Service] = [:]
    @ObservationIgnored private var accepted: [S3Connection.ID: AcceptedCertificates] = [:]
    /// `AcceptedCertificates` can't be observed, so views that show it read this too.
    private var certificateChanges = 0

    @ObservationIgnored private var assistantRequestsRead: Date?

    init(store: any ConnectionStoring) {
        self.store = store
        clusters = store.clusters
        do { assistants = try store.assistantAccess() } catch { assistantProblem = "The Keychain did not open these settings. \(error.localizedDescription)" }
        reload()
    }

    private func reload() {
        do {
            connections = try store.all().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            storeProblem = nil
        } catch { storeProblem = "The Keychain did not open the saved connections. \(error.localizedDescription)" }
        // Without the list, every location would look like one to remove.
        updateFinder()
    }

    func updateFinder() { if storeProblem == nil, store is ConnectionStore { finder.update(connections) } }

    /// Clusters by name, then connections added by hand. In a cluster, those that open all buckets are first.
    var groups: [(name: String, connections: [S3Connection])] {
        let clusters = Dictionary(grouping: connections.filter { $0.cluster != nil }) { $0.cluster! }
        let manual = connections.filter { $0.cluster == nil }
        return clusters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { ($0.key, $0.value.filter { $0.bucket == nil } + $0.value.filter { $0.bucket != nil }) }
            + (manual.isEmpty ? [] : [("Other", manual)])
    }

    func connection(_ id: S3Connection.ID?) -> S3Connection? { connections.first { $0.id == id } }

    func save(_ connection: S3Connection, accepted: AcceptedCertificates? = nil) throws {
        try store.save(connection)
        if let accepted { self.accepted[connection.id] = accepted }
        services[connection.id] = nil
        reload()
    }

    func remove(_ connection: S3Connection) throws {
        try store.remove(id: connection.id)
        services[connection.id] = nil
        accepted[connection.id] = nil
        changeAssistants { $0.forget(connection.id) }
        follows.forget(connection.id)
        reload()
    }

    // MARK: Clusters

    func cluster(_ id: SavedCluster.ID?) -> SavedCluster? { clusters.first { $0.id == id } }
    func connections(of cluster: SavedCluster) -> [S3Connection] { connections.filter { $0.source?.clusterID == cluster.id } }

    /// The cluster this connection's keys can be fetched from again.
    func source(of connection: S3Connection) -> SavedCluster? { cluster(connection.source?.clusterID) }

    func isAdded(_ choice: Kubeconfig.ClusterChoice) -> Bool { clusters.contains { $0.server == choice.server && $0.user == choice.user } }

    func save(_ cluster: SavedCluster) {
        if let index = clusters.firstIndex(where: { $0.id == cluster.id }) { clusters[index] = cluster } else { clusters.append(cluster) }
        clusters.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        store.clusters = clusters
    }

    func isNameFree(_ name: String, for id: SavedCluster.ID) -> Bool { !clusters.contains { $0.id != id && $0.name == name } && name != "Other" && !name.isEmpty }

    func freeName(_ choice: Kubeconfig.ClusterChoice) -> String {
        let name = choice.suggestedName, taken = Set(clusters.map(\.name))
        if !taken.contains(name) { return name }
        let withUser = "\(name), \(choice.user)"
        return taken.contains(withUser) ? "\(withUser) \(clusters.count + 1)" : withUser
    }

    func rename(_ cluster: SavedCluster, to name: String) throws {
        guard isNameFree(name, for: cluster.id), name != cluster.name else { return }
        for var connection in connections where connection.source?.clusterID == cluster.id || connection.cluster == cluster.name {
            connection.cluster = name
            try store.save(connection)
        }
        var renamed = cluster
        renamed.name = name
        save(renamed)
        reload()
    }

    /// Changes neither the kubeconfig nor the cluster.
    func remove(_ cluster: SavedCluster, keepingConnections: Bool) throws {
        if !keepingConnections { for connection in connections(of: cluster) { try remove(connection) } }
        clusters.removeAll { $0.id == cluster.id }
        store.clusters = clusters
    }

    // MARK: S3

    func service(_ connection: S3Connection) throws -> S3Service {
        if let service = services[connection.id] { return service }
        let service = try S3Service(connection, accepted: certificates(connection), log: logger)
        services[connection.id] = service
        return service
    }

    /// Requests end on other threads, in any order.
    var logger: RequestLog {
        { [weak self] entry in Task { @MainActor in self?.record(entry) } }
    }

    private func record(_ entry: RequestLogEntry) {
        log.insert(entry, at: 0)
        if log.count > 1000 { log.removeLast(log.count - 1000) }
        certificateChanges += 1
    }

    // MARK: Scans

    @ObservationIgnored private var scans: [String: ScanModel] = [:]

    /// The scan of a bucket, also when it did not start. Another one after the connection changed.
    func scan(of bucket: String, _ connection: S3Connection) -> ScanModel {
        let key = connection.id + "/" + bucket
        if let known = scans[key], known.connection == connection { return known }
        scans[key]?.stop()
        let new = ScanModel(connection, bucket: bucket)
        scans[key] = new
        return new
    }

    // MARK: Assistants

    /// An assistant reads this again for each request, so a change works immediately.
    func changeAssistants(_ change: (inout AssistantAccess) -> Void) {
        var new = assistants
        change(&new)
        guard new != assistants else { return }
        do {
            try store.save(new)
            assistants = new
            assistantProblem = nil
            if !new.isOn {
                try store.assistantLog?.removeAll()
                (assistantRequests, assistantRequestsRead) = ([], nil)
            }
        } catch { assistantProblem = "The app did not save this change. \(error.localizedDescription)" }
    }

    /// Other processes write these requests, so the log looks for new ones while it is open.
    func readAssistantRequests() {
        guard let log = store.assistantLog else { return }
        let modified = log.modified
        guard modified != assistantRequestsRead else { return }
        (assistantRequests, assistantRequestsRead) = (log.entries(), modified)
    }

    /// Newest first.
    var allRequests: [RequestLogEntry] { assistantRequests.isEmpty ? log : (log + assistantRequests).sorted { $0.date > $1.date } }

    // MARK: Certificates

    func certificates(_ connection: S3Connection) -> AcceptedCertificates {
        if let found = accepted[connection.id] { return found }
        let new = AcceptedCertificates(always: connection.acceptedCertificates)
        accepted[connection.id] = new
        return new
    }

    func certificateState(_ connection: S3Connection) -> CertificateState? {
        _ = certificateChanges
        return certificates(connection).state(host: connection.host, port: connection.port)
            ?? connection.acceptedCertificates[AcceptedCertificates.key(host: connection.host, port: connection.port)].map { .accepted($0) }
    }

    func usesAcceptedCertificate(_ connection: S3Connection) -> Bool {
        if case .accepted = certificateState(connection) { true } else { false }
    }

    func accept(_ problem: CertificateProblem, always: Bool, for connection: S3Connection) throws {
        let certificates = certificates(connection)
        certificates.accept(problem, always: always)
        certificateChanges += 1
        if always {
            var changed = connection
            changed.acceptedCertificates = certificates.saved
            try save(changed)
        }
    }

    func withdrawCertificate(_ connection: S3Connection) throws {
        let certificates = certificates(connection)
        certificates.withdraw(host: connection.host, port: connection.port)
        var changed = connection
        changed.acceptedCertificates = certificates.saved
        certificateChanges += 1
        // Saving also drops the client, whose open connections would skip the check.
        try save(changed)
    }
}

extension AcceptedCertificates {
    func accept(_ problem: CertificateProblem, always: Bool) {
        if always { acceptAlways(problem.certificate.sha256, host: problem.host, port: problem.port) }
        else { acceptUntilQuit(problem.certificate.sha256, host: problem.host, port: problem.port) }
    }
}

protocol ConnectionStoring {
    func all() throws -> [S3Connection]
    func save(_ connection: S3Connection) throws
    func remove(id: String) throws
    var clusters: [SavedCluster] { get nonmutating set }
    func assistantAccess() throws -> AssistantAccess
    func save(_ access: AssistantAccess) throws
    var assistantLog: AssistantLog? { get }
}

/// Clusters hold no secrets, so they live in the app's preferences.
extension ConnectionStore: ConnectionStoring {
    /// The one that the app, the Finder extension and assistants share.
    static var shared: ConnectionStore { ConnectionStore(accessGroup: Bundle.main.object(forInfoDictionaryKey: "KeychainGroup") as? String ?? "") }

    var assistantLog: AssistantLog? {
        (Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String)
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.map(AssistantLog.init)
    }

    var clusters: [SavedCluster] {
        get { UserDefaults.standard.data(forKey: "clusters").flatMap { try? JSONDecoder().decode([SavedCluster].self, from: $0) } ?? [] }
        nonmutating set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "clusters") }
    }
}

/// Where to find a cluster again. Holds the place of the kubeconfig, never anything secret from it.
struct SavedCluster: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    var kubeconfig: String
    var context: String
    var server: String
    var user: String
    var acceptedCertificates: [String: String] = [:]
    /// Fingerprint of the credential command the user allowed. A changed command is asked about again.
    var allowedCommand: String?
    var lastSearched: Date?
    var foundCount: Int?

    var shownPath: String { (kubeconfig as NSString).abbreviatingWithTildeInPath }

    static func fingerprint(_ command: Kubeconfig.ExecCommand) -> String {
        let parts = [command.command] + command.arguments + command.environment.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
/// Made-up connections to `Core/Scripts/fake_s3.py`, kept out of the Keychain. See `Scripts/demo.sh`.
/// The port after the given one serves the same over TLS.
final class DemoStore: ConnectionStoring {
    private var connections: [String: S3Connection] = [:]
    var clusters: [SavedCluster] = []
    private var access = AssistantAccess(isOn: true)
    let assistantLog: AssistantLog?

    init(port: Int, logFolder: String? = nil) {
        assistantLog = logFolder.map { AssistantLog(folder: URL(filePath: $0)) }
        guard port > 0 else { return }
        func add(_ name: String, _ cluster: String?, key: String = "demo", bucket: String? = nil, _ address: String? = nil) {
            connections[name] = S3Connection(id: name, name: name, cluster: cluster, endpoint: URL(string: address ?? "http://localhost:\(port)")!,
                                             accessKey: key, secretKey: "demo-secret", bucket: bucket)
        }
        add("build-artifacts", "cluster-a", bucket: "build-artifacts")
        add("reports", "cluster-a", bucket: "reports")
        add("slow", "cluster-a", bucket: "slow")
        add("new-bucket", "cluster-b", bucket: "empty")
        add("breaks", "cluster-b", bucket: "breaks")
        add("All buckets", nil)
        add("Rejected keys", nil, key: "wrong")
        add("No bucket list", nil, key: "nolist")
        add("Clock", nil, key: "clock")
        add("Unreachable", nil, "https://localhost:1")
        add("MinIO lab", nil, "https://localhost:\(port + 1)")
        for (name, bucket) in [("build-artifacts", "build-artifacts"), ("reports", "reports"), ("slow", "slow"), ("All buckets", "build-artifacts"),
                               ("All buckets", "many-objects"), ("Rejected keys", "empty"), ("MinIO lab", "versioned")] {
            access.set(bucket, of: connections[name]!, to: true)
        }
    }

    func assistantAccess() -> AssistantAccess { access }
    func save(_ access: AssistantAccess) { self.access = access }

    func all() -> [S3Connection] { Array(connections.values) }
    func save(_ connection: S3Connection) { connections[connection.id] = connection }
    func remove(id: String) { connections[id] = nil }
}
#endif
