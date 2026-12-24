import Foundation

/// A saved S3 connection. The whole value, keys included, is stored in the Keychain.
public struct S3Connection: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    /// The cluster it was found on, or nil when it was added by hand.
    public var cluster: String?
    public var endpoint: URL
    public var region: String
    public var accessKey: String
    public var secretKey: String
    /// Set when the connection opens one bucket.
    public var bucket: String?
    public var usesPathStyle: Bool
    /// "host:port" to the SHA-256 fingerprint the user chose to always trust.
    public var acceptedCertificates: [String: String]
    /// Buckets the user opened by name, for keys that can't list buckets.
    public var openedBuckets: [String]?

    public init(id: String = UUID().uuidString, name: String, cluster: String? = nil, endpoint: URL,
                region: String = "us-east-1", accessKey: String, secretKey: String, bucket: String? = nil,
                usesPathStyle: Bool = true, acceptedCertificates: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.cluster = cluster
        self.endpoint = endpoint
        self.region = region
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.bucket = bucket
        self.usesPathStyle = usesPathStyle
        self.acceptedCertificates = acceptedCertificates
    }

    public var host: String { endpoint.host() ?? "" }
    public var port: Int { endpoint.port ?? (endpoint.scheme == "http" ? 80 : 443) }
    public var usesTLS: Bool { endpoint.scheme != "http" }

    /// Reads what the user typed. A missing scheme means HTTPS. Nil when it isn't a server address.
    public static func endpoint(from text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text.contains("://") ? text : "https://" + text),
              ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host(), !host.isEmpty,
              url.user() == nil, url.query() == nil, url.path().isEmpty || url.path() == "/" else { return nil }
        var clean = URLComponents()
        clean.scheme = url.scheme?.lowercased()
        clean.host = host
        clean.port = url.port
        return clean.url
    }

    public var isAWS: Bool {
        guard let host = endpoint.host()?.lowercased() else { return false }
        return host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn")
    }
}

// Keeps the keys out of logs, string interpolation and test failures.
extension S3Connection: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "S3Connection(\(name), \(endpoint.absoluteString), keys hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["name": name, "endpoint": endpoint.absoluteString]) }
}
