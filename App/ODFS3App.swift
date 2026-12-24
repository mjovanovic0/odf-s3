import FileProvider
import KubeCore
import S3Core
import SwiftUI

/// Milestone 0 only: saves one connection from a cluster and shows it in Finder.
/// Started with `--connect KUBECONFIG CONTEXT CLAIM NAMESPACE CLUSTER-NAME`, or `--remove` to undo it.
@main
struct ODFS3App: App {
    @State private var status = "Nothing set up."

    var body: some Scene {
        Window("ODF S3", id: "main") {
            Text(status)
                .textSelection(.enabled)
                .frame(minWidth: 420, minHeight: 160)
                .padding()
                .task { await start() }
        }
    }

    private func start() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            if arguments.first == "--connect", arguments.count == 6 {
                status = "Connecting…"
                status = try await connect(Array(arguments.dropFirst()))
            } else if arguments.first == "--remove" {
                try await NSFileProviderManager.removeAllDomains()
                for connection in try store.all() { try store.remove(id: connection.id) }
                status = "Removed from Finder and the Keychain."
            }
        } catch {
            status = "Failed: \(error)"
        }
        // Read by the check script. Holds no keys.
        try? status.write(to: .temporaryDirectory.appending(path: "odf-s3-status.txt"), atomically: true, encoding: .utf8)
    }

    private var store: ConnectionStore {
        ConnectionStore(accessGroup: Bundle.main.object(forInfoDictionaryKey: "KeychainGroup") as? String ?? "")
    }

    private func connect(_ arguments: [String]) async throws -> String {
        let (path, context, claimName, namespace, cluster) = (arguments[0], arguments[1], arguments[2], arguments[3], arguments[4])
        let client = try await KubeClient(Kubeconfig(contentsOf: URL(filePath: path)), context: context, allowCommand: { _ in false })
        let claim = try await BucketClaim(named: claimName, namespace: namespace, on: client)
        let connection = S3Connection(
            id: "\(cluster).\(claimName)", name: claimName, cluster: cluster, endpoint: claim.endpoint,
            accessKey: claim.accessKey, secretKey: claim.secretKey, bucket: claim.bucket)
        try store.save(connection)
        let domain = NSFileProviderDomain(identifier: .init(cluster), displayName: cluster)
        domain.supportsSyncingTrash = false
        try await NSFileProviderManager.add(domain)
        return "\(claim.bucket) is in Finder, under \(cluster)."
    }
}
