import Foundation
import Yams

/// The parts of a kubeconfig the app uses. Values that are secrets stay in this type and are never logged.
public struct Kubeconfig: Sendable {
    public struct Context: Sendable, Equatable {
        public var name: String
        public var cluster: String
        public var user: String
        public var namespace: String?
    }

    public struct ClusterChoice: Sendable, Equatable, Identifiable {
        public var context: String
        public var server: String
        public var user: String
        public var id: String { context }

        /// "cluster-a" for https://api.cluster-a.example.com:6443, otherwise the context's own name.
        public var suggestedName: String {
            let labels = (URL(string: server)?.host() ?? "").split(separator: ".")
            return labels.count > 2 && labels[0] == "api" ? String(labels[1]) : context
        }
    }

    public struct Cluster: Sendable {
        public var server: URL
        public var authority: Data?
        public var skipsVerification: Bool
        public var tlsServerName: String?
    }

    public struct ExecCommand: Sendable, Equatable {
        public var command: String
        public var arguments: [String]
        public var environment: [String: String]
        public var apiVersion: String
        public var providesClusterInfo: Bool
        public var installHint: String?
    }

    public enum Login: Sendable {
        case token(String)
        case certificate(certificate: Data, key: Data)
        case exec(ExecCommand)
        case basic(user: String, password: String)
        /// The user entry holds no credentials, for example after `oc logout`.
        case none
    }

    public enum Failure: Error, Equatable {
        case missingFile(String)
        case unreadableFile(String)
        case invalid(path: String, line: Int?, reason: String)
        case unknownContext(String)
        case unknownCluster(String)
        case unknownUser(String)
        case unsupported(String)
    }

    public private(set) var contexts: [Context] = []
    public private(set) var currentContext: String?
    private var clusters: [String: RawCluster] = [:]
    private var users: [String: RawUser] = [:]
    private let directory: URL
    private let path: String

    public init(contentsOf url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missingFile(url.path) }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.unreadableFile(url.path) }
        try self.init(yaml: text, path: url.path)
    }

    /// - Parameter path: where the text came from. Relative file names inside it are resolved against its folder.
    public init(yaml: String, path: String) throws {
        self.path = path
        directory = URL(filePath: path).deletingLastPathComponent()
        let raw: RawConfig
        do {
            raw = try YAMLDecoder().decode(RawConfig.self, from: yaml)
        } catch {
            // Yams quotes the offending text in its messages, which could be a token. Keep the line only.
            throw Failure.invalid(path: path, line: Self.line(of: error), reason: "not a valid kubeconfig")
        }
        for entry in raw.clusters ?? [] where clusters[entry.name] == nil { clusters[entry.name] = entry.cluster }
        for entry in raw.users ?? [] where users[entry.name] == nil { users[entry.name] = entry.user ?? RawUser() }
        contexts = (raw.contexts ?? []).map {
            Context(name: $0.name, cluster: $0.context.cluster, user: $0.context.user ?? "", namespace: $0.context.namespace)
        }
        currentContext = raw.currentContext.flatMap { $0.isEmpty ? nil : $0 }
    }

    public func context(named name: String) throws -> Context {
        guard let context = contexts.first(where: { $0.name == name }) else { throw Failure.unknownContext(name) }
        return context
    }

    public func cluster(for context: Context) throws -> Cluster {
        guard let raw = clusters[context.cluster], let server = raw.server.flatMap(URL.init(string:)), server.host() != nil else {
            throw Failure.unknownCluster(context.cluster)
        }
        if raw.proxyURL?.isEmpty == false { throw Failure.unsupported("proxy-url") }
        return Cluster(server: server,
                       authority: try value(raw.authorityData, file: raw.authority, field: "certificate-authority-data"),
                       skipsVerification: raw.skipsVerification ?? false, tlsServerName: raw.tlsServerName)
    }

    /// The login kubectl would use: a client certificate, then a token, then basic, then a credential command.
    public func login(for context: Context) throws -> Login {
        guard let user = users[context.user] else { throw Failure.unknownUser(context.user) }
        if let certificate = try value(user.certificateData, file: user.certificate, field: "client-certificate-data"),
           let key = try value(user.keyData, file: user.key, field: "client-key-data") {
            return .certificate(certificate: certificate, key: key)
        }
        if let token = user.token, !token.isEmpty { return .token(token) }
        if let file = user.tokenFile, !file.isEmpty {
            return .token(String(decoding: try read(file), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let name = user.username, !name.isEmpty { return .basic(user: name, password: user.password ?? "") }
        if let exec = user.exec {
            // Only a name with a slash in it is a path. Others are looked up in PATH.
            let command = exec.command.contains("/") && !exec.command.hasPrefix("/")
                ? directory.appending(path: exec.command).standardizedFileURL.path : exec.command
            return .exec(ExecCommand(
                command: command, arguments: exec.args ?? [],
                environment: Dictionary((exec.env ?? []).map { ($0.name, $0.value) }) { $1 },
                apiVersion: exec.apiVersion ?? "client.authentication.k8s.io/v1",
                providesClusterInfo: exec.provideClusterInfo ?? false, installHint: exec.installHint))
        }
        if user.authProvider != nil { throw Failure.unsupported("auth-provider") }
        return .none
    }

    /// Contexts worth choosing between. `oc` adds one per project, so those with the same server and user are one,
    /// shown by the current context if it is among them.
    public var clusterChoices: [ClusterChoice] {
        var found: [ClusterChoice] = []
        for context in contexts.filter({ $0.name == currentContext }) + contexts {
            let server = clusters[context.cluster]?.server ?? "", user = Self.userName(context.user)
            if !found.contains(where: { $0.server == server && $0.user == user }) {
                found.append(ClusterChoice(context: context.name, server: server, user: user))
            }
        }
        let order = Dictionary(contexts.enumerated().map { ($1.name, $0) }) { first, _ in first }
        return found.sorted { order[$0.context, default: 0] < order[$1.context, default: 0] }
    }

    /// False after `oc logout`, or when the user entry is missing.
    func hasLogin(_ context: String) -> Bool {
        guard let login = try? login(for: self.context(named: context)) else { return false }
        if case .none = login { return false }
        return true
    }

    /// `oc login` names users like "jdoe/api-cluster-a-example-com:6443".
    static func userName(_ name: String) -> String { name.split(separator: "/").first.map(String.init) ?? name }

    private func value(_ base64: String?, file: String?, field: String) throws -> Data? {
        if let base64, !base64.isEmpty {
            guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
                throw Failure.invalid(path: path, line: nil, reason: "\(field) is not valid base64")
            }
            return data
        }
        guard let file, !file.isEmpty else { return nil }
        return try read(file)
    }

    private func read(_ file: String) throws -> Data {
        let url = file.hasPrefix("/") ? URL(filePath: file) : directory.appending(path: file)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure.missingFile(url.path) }
        guard let data = try? Data(contentsOf: url) else { throw Failure.unreadableFile(url.path) }
        return data
    }

    private static func line(of error: any Error) -> Int? {
        var error = error
        if case DecodingError.dataCorrupted(let context) = error, let underlying = context.underlyingError { error = underlying }
        return switch error as? YamlError {
        case .scanner(_, _, let mark, _), .parser(_, _, let mark, _), .composer(_, _, let mark, _): mark.line
        default: nil
        }
    }
}

extension Kubeconfig.Login: CustomStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .token: "token"
        case .certificate: "client certificate"
        case .exec: "credential command"
        case .basic: "user name and password"
        case .none: "no credentials"
        }
    }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

extension Kubeconfig: CustomStringConvertible, CustomReflectable {
    public var description: String { "Kubeconfig(\(contexts.count) contexts)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

private struct RawConfig: Decodable {
    struct NamedCluster: Decodable { var name: String; var cluster: RawCluster }
    struct NamedUser: Decodable { var name: String; var user: RawUser? }
    struct NamedContext: Decodable { var name: String; var context: RawContext }
    var clusters: [NamedCluster]?
    var users: [NamedUser]?
    var contexts: [NamedContext]?
    var currentContext: String?
    enum CodingKeys: String, CodingKey { case clusters, users, contexts, currentContext = "current-context" }
}

private struct RawContext: Decodable { var cluster: String; var user: String?; var namespace: String? }

private struct RawCluster: Decodable, Sendable {
    var server: String?, authority: String?, authorityData: String?, skipsVerification: Bool?
    var tlsServerName: String?, proxyURL: String?
    enum CodingKeys: String, CodingKey {
        case server, authority = "certificate-authority", authorityData = "certificate-authority-data"
        case skipsVerification = "insecure-skip-tls-verify", tlsServerName = "tls-server-name", proxyURL = "proxy-url"
    }
}

private struct RawUser: Decodable, Sendable {
    struct Exec: Decodable, Sendable {
        struct Variable: Decodable, Sendable { var name: String; var value: String }
        var command: String, args: [String]?, env: [Variable]?, apiVersion: String?
        var provideClusterInfo: Bool?, installHint: String?
    }
    struct Provider: Decodable, Sendable { var name: String? }
    var token: String?, tokenFile: String?, certificate: String?, certificateData: String?
    var key: String?, keyData: String?, username: String?, password: String?, exec: Exec?, authProvider: Provider?
    enum CodingKeys: String, CodingKey {
        case token, tokenFile, username, password, exec
        case certificate = "client-certificate", certificateData = "client-certificate-data"
        case key = "client-key", keyData = "client-key-data", authProvider = "auth-provider"
    }
}
