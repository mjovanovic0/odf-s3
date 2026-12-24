import Foundation

/// Something on a cluster that can become an S3 connection.
public struct FoundConnection: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case mcgAccount = "account", claim, rgwUser = "user" }
    public enum State: Equatable, Sendable {
        case checking, ready
        /// The claim's own phase, such as "Pending".
        case notBound(String)
        case denied(Permission)
        case incomplete(String)
    }

    public var kind: Kind
    public var name: String
    public var namespace: String
    public var secret: String
    /// Claims open one bucket. Nil means all buckets of the account.
    public var bucket: String?
    public var region: String?
    public var host: BucketHost?
    public var isRGW: Bool
    public var state = State.checking

    public var id: String { "\(kind.rawValue)/\(namespace)/\(name)" }
}

public enum FoundEndpoint: Equatable, Sendable {
    case known(URL)
    /// The usual address, because the user may not read Routes.
    case suggested(URL?, Permission)
    /// The Routes were read, and none leads to the service.
    case notExposed
}

/// What was found so far. Grows while the search runs.
public struct ClusterReport: Equatable, Sendable {
    public var user = ""
    /// Of OpenShift Data Foundation. Nil when the user may not see it.
    public var version: String?
    public var connections: [FoundConnection] = []
    public var endpoints: [BucketHost: FoundEndpoint] = [:]
    /// Sources that couldn't be read at all.
    public var missing: [Permission] = []
    public var isFinished = false

    public init() {}

    /// Every permission the user lacks, once each.
    public var allMissing: [Permission] {
        var seen: Set<Permission> = []
        let denied = connections.compactMap { if case .denied(let permission) = $0.state { permission } else { nil } }
        return (denied + missing).filter { seen.insert($0).inserted }
    }
}

/// The two halves of an S3 key pair. Hidden from logs.
public struct S3Keys: Sendable, CustomStringConvertible, CustomReflectable {
    public let access: String
    public let secret: String
    public var description: String { "S3Keys(hidden)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Finds S3 connections on one cluster. Reads no Secret: it only asks whether the user may.
public actor Discovery {
    public enum Failure: Error, Equatable {
        case noDataFoundation
        case incompleteSecret(String)
        case missingSecret(String, namespace: String)
        case denied(Permission)
    }

    /// ODF is always installed here.
    public static let storage = "openshift-storage"

    private let client: KubeClient
    private let onUpdate: @Sendable (ClusterReport) -> Void
    private var report = ClusterReport()
    private var routes: [String: Task<[Route], any Error>] = [:]
    private var secretAccess: [String: Task<Bool, any Error>] = [:]
    private var provisioners: [String: String] = [:]

    public init(_ client: KubeClient, onUpdate: @escaping @Sendable (ClusterReport) -> Void = { _ in }) {
        self.client = client
        self.onUpdate = onUpdate
    }

    // MARK: Objects

    private struct Metadata: Decodable {
        struct Owner: Decodable { var kind: String }
        var name: String, namespace: String?, ownerReferences: [Owner]?
    }
    private struct Named: Decodable { var metadata: Metadata }
    private struct Groups: Decodable { struct Group: Decodable { var name: String }; var groups: [Group] }
    private struct ConfigMap: Decodable { var data: [String: String]? }
    private struct Secret: Decodable { var data: [String: Data]? }
    private struct StorageClass: Decodable { var metadata: Metadata; var provisioner: String }
    private struct StorageCluster: Decodable { struct Status: Decodable { var version: String? }; var status: Status? }
    private struct Claim: Decodable {
        struct Spec: Decodable { var storageClassName: String?, bucketName: String? }
        struct Status: Decodable { var phase: String? }
        var metadata: Metadata, spec: Spec?, status: Status?
    }
    private struct StoreUser: Decodable {
        struct Spec: Decodable { var store: String? }
        struct Status: Decodable { var info: [String: String]?; var phase: String? }
        var metadata: Metadata, spec: Spec?, status: Status?
    }
    private struct RouteObject: Decodable {
        struct Spec: Decodable {
            struct Target: Decodable { var kind: String?, name: String }
            struct TLS: Decodable { var termination: String? }
            struct Port: Decodable {
                var targetPort: String
                enum CodingKeys: String, CodingKey { case targetPort }
                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    // A name or a number.
                    targetPort = try (try? values.decode(String.self, forKey: .targetPort)) ?? String(values.decode(Int.self, forKey: .targetPort))
                }
            }
            var host: String?, path: String?, to: Target, port: Port?, tls: TLS?
        }
        struct Status: Decodable {
            struct Ingress: Decodable {
                struct Condition: Decodable { var type: String, status: String }
                var conditions: [Condition]?
            }
            var ingress: [Ingress]?
        }
        var metadata: Metadata, spec: Spec, status: Status?
    }

    // MARK: Searching

    @discardableResult
    public func run() async throws -> ClusterReport {
        report = ClusterReport()
        // Every logged-in user may read these, so a failure here is about the login or the server.
        let groups = Set(try await (client.get("apis") as Groups).groups.map(\.name))
        guard groups.contains("noobaa.io") || groups.contains("objectbucket.io") else { throw Failure.noDataFoundation }
        report.user = (try? await (client.get("apis/user.openshift.io/v1/users/~") as Named).metadata.name) ?? ""
        send()

        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask { await self.findVersion() }
            if groups.contains("noobaa.io") { tasks.addTask { try await self.findAccount() } }
            if groups.contains("objectbucket.io") { tasks.addTask { try await self.findClaims() } }
            if groups.contains("ceph.rook.io") { tasks.addTask { try await self.findStoreUsers() } }
            try await tasks.waitForAll()
        }
        report.isFinished = true
        send()
        return report
    }

    private func send() { onUpdate(report) }

    private func findVersion() async {
        let clusters: [StorageCluster]? = try? await client.list("apis/ocs.openshift.io/v1/namespaces/\(Self.storage)/storageclusters")
        report.version = clusters?.first?.status?.version
        send()
    }

    /// Runs `read`, or notes the permission it lacks.
    private func unlessDenied<T: Sendable>(_ permission: Permission, _ read: () async throws -> T) async throws -> T? {
        do { return try await read() } catch let error as KubeClient.StatusError where error.code == 403 {
            report.missing.append(permission)
            send()
            return nil
        }
    }

    private func findAccount() async throws {
        // Ordinary users can't see the NooBaa resource, but its API being there is enough.
        if let systems: [Named] = try? await client.list("apis/noobaa.io/v1alpha1/namespaces/\(Self.storage)/noobaas"), systems.isEmpty { return }
        try await add(FoundConnection(kind: .mcgAccount, name: "MCG, all buckets", namespace: Self.storage, secret: "noobaa-admin",
                                      host: .service(name: "s3", namespace: Self.storage), isRGW: false))
    }

    private func findClaims() async throws {
        let classes: [StorageClass]? = try? await client.list("apis/storage.k8s.io/v1/storageclasses")
        for found in classes ?? [] { provisioners[found.metadata.name] = found.provisioner }
        let path = "apis/objectbucket.io/v1alpha1/objectbucketclaims"
        do {
            let claims: [Claim] = try await client.list(path)
            try await add(claims)
        } catch let error as KubeClient.StatusError where error.code == 403 {
            // Look in every project the user can open instead.
            let projects: [Named] = try await client.list("apis/project.openshift.io/v1/projects")
            if projects.isEmpty { report.missing.append(Permission("list", "objectbucketclaims", group: "objectbucket.io")) }
            try await Self.inParallel(projects.map(\.metadata.name)) { _ = try await self.findClaims(in: $0) }
        }
    }

    /// Looks in one project the user named. Returns false when that isn't allowed.
    public func look(in project: String) async throws -> Bool {
        report.missing.removeAll { $0.resource == "objectbucketclaims" && $0.namespace == project }
        let isAllowed = try await findClaims(in: project)
        send()
        return isAllowed
    }

    private func findClaims(in project: String) async throws -> Bool {
        let permission = Permission("list", "objectbucketclaims", group: "objectbucket.io", namespace: project)
        let claims: [Claim]? = try await unlessDenied(permission) {
            try await client.list("apis/objectbucket.io/v1alpha1/namespaces/\(project)/objectbucketclaims")
        }
        if let claims { try await add(claims) }
        return claims != nil
    }

    private func add(_ claims: [Claim]) async throws {
        try await Self.inParallel(claims) { try await self.add($0) }
    }

    private func add(_ claim: Claim) async throws {
        let namespace = claim.metadata.namespace ?? "", className = claim.spec?.storageClassName ?? ""
        let provisioner = provisioners[className] ?? className
        var found = FoundConnection(kind: .claim, name: claim.metadata.name, namespace: namespace, secret: claim.metadata.name,
                                    bucket: claim.spec?.bucketName, isRGW: provisioner.contains("ceph") && !provisioner.contains("noobaa"))
        let phase = claim.status?.phase ?? "Pending"
        guard phase == "Bound" else {
            found.state = .notBound(phase)
            return put(found)
        }
        put(found)
        do {
            // The provisioner writes a ConfigMap with the name of the claim. It holds no secrets.
            let data = try await (client.get("api/v1/namespaces/\(namespace)/configmaps/\(claim.metadata.name)") as ConfigMap).data ?? [:]
            found.bucket = data["BUCKET_NAME"] ?? found.bucket
            found.region = data["BUCKET_REGION"].flatMap { $0.isEmpty ? nil : $0 }
            found.host = BucketHost(host: data["BUCKET_HOST"] ?? "", port: data["BUCKET_PORT"].flatMap(Int.init))
        } catch let error as KubeClient.StatusError where error.code == 403 {
            found.state = .denied(Permission("get", "configmaps", namespace: namespace, name: claim.metadata.name))
            return put(found)
        } catch let error as KubeClient.StatusError where error.code == 404 {
            found.state = .incomplete("Its ConfigMap is missing")
            return put(found)
        }
        guard found.host != nil, found.bucket?.isEmpty == false else {
            found.state = .incomplete("Its ConfigMap names no bucket or host")
            return put(found)
        }
        try await add(found)
    }

    private func findStoreUsers() async throws {
        let users: [StoreUser]? = try await unlessDenied(Permission("list", "cephobjectstoreusers", group: "ceph.rook.io", namespace: Self.storage)) {
            try await client.list("apis/ceph.rook.io/v1/namespaces/\(Self.storage)/cephobjectstoreusers")
        }
        try await Self.inParallel(users ?? []) { user in
            // The operators' own users. One of them owns the storage behind MCG, where a change could corrupt its buckets.
            let isSystem = (user.metadata.ownerReferences ?? []).contains { ["NooBaa", "StorageCluster", "CephObjectStore"].contains($0.kind) }
            guard !isSystem, user.metadata.name != "noobaa-ceph-objectstore-user", let store = user.spec?.store else { return }
            try await self.add(FoundConnection(
                kind: .rgwUser, name: user.metadata.name, namespace: Self.storage,
                secret: user.status?.info?["secretName"] ?? "rook-ceph-object-user-\(store)-\(user.metadata.name)",
                host: .service(name: "rook-ceph-rgw-\(store)", namespace: Self.storage), isRGW: true))
        }
    }

    /// Checks the Secret and finds the endpoint.
    private func add(_ connection: FoundConnection) async throws {
        var found = connection
        put(found)
        if let host = found.host { try await findEndpoint(host) }
        let permission = Permission("get", "secrets", namespace: found.namespace, name: found.secret)
        found.state = try await mayRead(permission) ? .ready : .denied(permission)
        put(found)
    }

    private func put(_ found: FoundConnection) {
        if let index = report.connections.firstIndex(where: { $0.id == found.id }) { report.connections[index] = found }
        else { report.connections.append(found) }
        let order: [FoundConnection.Kind] = [.mcgAccount, .claim, .rgwUser]
        report.connections.sort { (order.firstIndex(of: $0.kind)!, $0.namespace, $0.name) < (order.firstIndex(of: $1.kind)!, $1.namespace, $1.name) }
        send()
    }

    /// Most users may read all secrets of a namespace or none, so that is asked once.
    private func mayRead(_ permission: Permission) async throws -> Bool {
        let namespace = permission.namespace ?? ""
        let all = secretAccess[namespace] ?? Task { [client] in try await client.isAllowed(Permission("get", "secrets", namespace: namespace)) }
        secretAccess[namespace] = all
        if try await all.value { return true }
        return try await client.isAllowed(permission)
    }

    private func findEndpoint(_ host: BucketHost) async throws {
        switch host {
        case .external(let url): report.endpoints[host] = .known(url)
        case .service(let service, let namespace):
            let list = routes[namespace] ?? Task { [client] in try await Self.routes(client, namespace) }
            routes[namespace] = list
            do {
                report.endpoints[host] = RouteMap.endpoint(for: service, in: try await list.value).map { .known($0) } ?? .notExposed
            } catch let error as KubeClient.StatusError where error.code == 403 {
                // Every logged-in user may read where the console is, and so the cluster's domain.
                let console = try? await (client.get("api/v1/namespaces/openshift-config-managed/configmaps/console-public") as ConfigMap).data?["consoleURL"]
                report.endpoints[host] = .suggested(console.flatMap { RouteMap.usualEndpoint(for: service, namespace: namespace, consoleURL: $0) },
                                                    Permission("list", "routes", group: "route.openshift.io", namespace: namespace))
            }
        }
        send()
    }

    private static func routes(_ client: KubeClient, _ namespace: String) async throws -> [Route] {
        let found: [RouteObject] = try await client.list("apis/route.openshift.io/v1/namespaces/\(namespace)/routes")
        return found.map { route in
            Route(name: route.metadata.name, host: route.spec.host ?? "", service: route.spec.to.name, targetPort: route.spec.port?.targetPort ?? "",
                  path: route.spec.path ?? "", termination: route.spec.tls.map { $0.termination ?? "edge" },
                  isAdmitted: (route.status?.ingress ?? []).contains { ($0.conditions ?? []).contains { $0.type == "Admitted" && $0.status == "True" } })
        }
    }

    // MARK: Keys

    /// Reads one Secret. Called only for connections the user chose.
    public static func keys(secret: String, namespace: String, on client: KubeClient) async throws -> S3Keys {
        let data: [String: Data]
        do {
            data = try await (client.get("api/v1/namespaces/\(namespace)/secrets/\(secret)") as Secret).data ?? [:]
        } catch let error as KubeClient.StatusError where error.code == 403 {
            throw Failure.denied(Permission("get", "secrets", namespace: namespace, name: secret))
        } catch let error as KubeClient.StatusError where error.code == 404 {
            throw Failure.missingSecret(secret, namespace: namespace)
        }
        func value(_ names: String...) -> String? {
            names.compactMap { data[$0] }.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        // Claims and MCG use the first names, Rook's users the second.
        guard let access = value("AWS_ACCESS_KEY_ID", "AccessKey"), let key = value("AWS_SECRET_ACCESS_KEY", "SecretKey") else {
            throw Failure.incompleteSecret(secret)
        }
        return S3Keys(access: access, secret: key)
    }

    /// Eight at a time, so a cluster with hundreds of claims isn't flooded.
    private static func inParallel<Item: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for (index, item) in items.enumerated() {
                if index >= 8 { try await tasks.next() }
                tasks.addTask { try await work(item) }
            }
            try await tasks.waitForAll()
        }
    }
}
