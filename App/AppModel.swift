import FileProvider
import Observation
import S3Core
import SwiftUI

/// What all windows share: saved connections, their S3 clients, the request log and transfers.
@MainActor @Observable
final class AppModel {
    enum SettingsTab { case general, connections }

    private(set) var connections: [S3Connection] = []
    private(set) var storeProblem: String?
    private(set) var log: [RequestLogEntry] = []
    var settingsTab = SettingsTab.general
    /// The connection shown in Settings.
    var editedConnection: S3Connection.ID?
    let transfers = Transfers()

    @ObservationIgnored private let store: any ConnectionStoring
    @ObservationIgnored private var services: [S3Connection.ID: S3Service] = [:]
    @ObservationIgnored private var accepted: [S3Connection.ID: AcceptedCertificates] = [:]
    /// `AcceptedCertificates` can't be observed, so views that show it read this too.
    private var certificateChanges = 0

    init(store: any ConnectionStoring) {
        self.store = store
        reload()
    }

    private func reload() {
        do {
            connections = try store.all().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            storeProblem = nil
        } catch { storeProblem = "The Keychain didn’t open the saved connections. \(error.localizedDescription)" }
    }

    /// Clusters by name, then connections added by hand.
    var groups: [(name: String, connections: [S3Connection])] {
        let clusters = Dictionary(grouping: connections.filter { $0.cluster != nil }) { $0.cluster! }
        let manual = connections.filter { $0.cluster == nil }
        return clusters.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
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
        reload()
        // A location in Finder without any connection left would only show errors.
        if let cluster = connection.cluster, !connections.contains(where: { $0.cluster == cluster }), store is ConnectionStore {
            Task {
                for domain in (try? await NSFileProviderManager.domains()) ?? [] where domain.identifier.rawValue == cluster {
                    try? await NSFileProviderManager.remove(domain)
                }
            }
        }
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
}

extension ConnectionStore: ConnectionStoring {}

#if DEBUG
/// Made-up connections to `Core/Scripts/fake_s3.py`, kept out of the Keychain. See `Scripts/demo.sh`.
/// The port after the given one serves the same over TLS.
final class DemoStore: ConnectionStoring {
    private var connections: [String: S3Connection] = [:]

    init(port: Int) {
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
    }

    func all() -> [S3Connection] { Array(connections.values) }
    func save(_ connection: S3Connection) { connections[connection.id] = connection }
    func remove(id: String) { connections[id] = nil }
}
#endif
