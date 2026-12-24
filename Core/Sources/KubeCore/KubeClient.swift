import Foundation
import S3Core

/// Reads from one cluster. It can only send GET, so it can't change anything there.
public final class KubeClient: Sendable {
    public struct StatusError: Error, Equatable {
        public var code: Int
        public var reason: String?
        public var message: String?
    }

    private struct Status: Decodable { var reason: String?; var message: String? }

    public let server: URL
    private let transport: HTTPTransport
    private let authorization: String?

    /// - Parameter allowCommand: asked before a credential command runs.
    public init(_ config: Kubeconfig, context name: String, accepted: AcceptedCertificates = AcceptedCertificates(),
                allowCommand: @Sendable (Kubeconfig.ExecCommand) async -> Bool) async throws {
        let context = try config.context(named: name)
        let cluster = try config.cluster(for: context)
        // The certificate would be checked against the wrong name.
        if cluster.tlsServerName != nil { throw Kubeconfig.Failure.unsupported("tls-server-name") }
        var login = try config.login(for: context)
        if case .exec(let command) = login {
            guard await allowCommand(command) else { throw ExecCredential.Failure.notAllowed }
            login = try await ExecCredential.run(command, cluster: cluster)
        }

        var identity: ClientIdentity?
        switch login {
        case .certificate(let certificate, let key):
            identity = try ClientIdentity(certificatePEM: certificate, keyPEM: key)
            authorization = nil
        case .token(let token):
            authorization = "Bearer \(token)"
        case .basic(let user, let password):
            authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        case .exec, .none:
            authorization = nil
        }
        server = cluster.server
        transport = HTTPTransport(accepted: accepted, authorities: cluster.authority.map(PEM.certificates) ?? [], identity: identity)
    }

    public func get<Value: Decodable>(_ path: String, query: [URLQueryItem] = [], as type: Value.Type = Value.self) async throws -> Value {
        var request = URLRequest(url: server.appending(path: path).appending(queryItems: query))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await transport.send(request)
        guard response.statusCode == 200 else {
            let status = try? JSONDecoder().decode(Status.self, from: data)
            throw StatusError(code: response.statusCode, reason: status?.reason, message: status?.message)
        }
        return try JSONDecoder().decode(Value.self, from: data)
    }
}

/// Reads the connection details of one object bucket claim.
public struct BucketClaim: Sendable {
    public var bucket: String
    public var accessKey: String
    public var secretKey: String
    public var endpoint: URL

    private struct Secret: Decodable { var data: [String: Data] }
    private struct ConfigMap: Decodable { var data: [String: String] }
    private struct Route: Decodable {
        struct Spec: Decodable { var host: String }
        var spec: Spec
    }

    public enum Failure: Error { case incomplete }

    /// Milestone 0 shortcut: takes MCG's `s3` Route by name. Route mapping comes with milestone 2.
    public init(named name: String, namespace: String, on client: KubeClient) async throws {
        let map: ConfigMap = try await client.get("api/v1/namespaces/\(namespace)/configmaps/\(name)")
        let route: Route = try await client.get("apis/route.openshift.io/v1/namespaces/openshift-storage/routes/s3")
        let secret: Secret = try await client.get("api/v1/namespaces/\(namespace)/secrets/\(name)")
        guard let bucket = map.data["BUCKET_NAME"], let access = secret.data["AWS_ACCESS_KEY_ID"],
              let key = secret.data["AWS_SECRET_ACCESS_KEY"], let endpoint = URL(string: "https://\(route.spec.host)") else {
            throw Failure.incomplete
        }
        self.bucket = bucket
        accessKey = String(decoding: access, as: UTF8.self)
        secretKey = String(decoding: key, as: UTF8.self)
        self.endpoint = endpoint
    }
}

extension BucketClaim: CustomStringConvertible, CustomReflectable {
    public var description: String { "BucketClaim(\(bucket), keys hidden)" }
    public var customMirror: Mirror { Mirror(self, children: ["bucket": bucket]) }
}
