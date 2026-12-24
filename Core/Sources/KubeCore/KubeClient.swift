import Foundation
import S3Core

/// Reads from one cluster. It can't change anything there: it sends GET, and one kind of POST that only asks
/// what the user may do, as `oc auth can-i` does. Kubernetes stores nothing for that question.
public final class KubeClient: Sendable {
    public struct StatusError: Error, Equatable {
        public var code: Int
        public var reason: String?
        public var message: String?

        public init(code: Int, reason: String? = nil, message: String? = nil) {
            self.code = code
            self.reason = reason
            self.message = message
        }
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
        try await send(URLRequest(url: server.appending(path: path).appending(queryItems: query)))
    }

    /// Every item of a list, page by page.
    func list<Item: Decodable>(_ path: String, of type: Item.Type = Item.self) async throws -> [Item] {
        var found: [Item] = [], token = ""
        repeat {
            var query = [URLQueryItem(name: "limit", value: "500")]
            if !token.isEmpty { query.append(URLQueryItem(name: "continue", value: token)) }
            let page: ListPage<Item> = try await get(path, query: query)
            found += page.items ?? []
            token = page.metadata?.continue ?? ""
        } while !token.isEmpty
        return found
    }

    /// The same question as `oc auth can-i`.
    func isAllowed(_ permission: Permission) async throws -> Bool {
        struct Review: Encodable {
            struct Spec: Encodable {
                struct Attributes: Encodable { var verb: String, group: String, resource: String, namespace: String?, name: String? }
                var resourceAttributes: Attributes
            }
            var apiVersion = "authorization.k8s.io/v1", kind = "SelfSubjectAccessReview"
            var spec: Spec
        }
        // Kubernetes leaves empty fields out when it repeats the question, so only the answer is read.
        struct Answer: Decodable {
            struct Status: Decodable { var allowed: Bool? }
            var status: Status?
        }
        var request = URLRequest(url: server.appending(path: "apis/authorization.k8s.io/v1/selfsubjectaccessreviews"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Review(spec: .init(resourceAttributes: .init(
            verb: permission.verb, group: permission.group, resource: permission.resource, namespace: permission.namespace, name: permission.name))))
        let answer: Answer = try await send(request)
        return answer.status?.allowed ?? false
    }

    private func send<Value: Decodable>(_ request: URLRequest) async throws -> Value {
        var request = request
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await transport.send(request)
        guard (200...201).contains(response.statusCode) else {
            let status = try? JSONDecoder().decode(Status.self, from: data)
            throw StatusError(code: response.statusCode, reason: status?.reason, message: status?.message)
        }
        return try JSONDecoder().decode(Value.self, from: data)
    }
}

private struct ListPage<Item: Decodable>: Decodable {
    struct Metadata: Decodable { var `continue`: String? }
    var metadata: Metadata?
    var items: [Item]?
}
