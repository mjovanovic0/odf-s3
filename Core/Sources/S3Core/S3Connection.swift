import Foundation

/// The Secret that holds a connection's keys.
public struct ClusterSource: Codable, Sendable, Equatable {
    /// The saved cluster.
    public var clusterID: String
    /// What it was found as, such as "claim/team-a/reports". Unique on its cluster.
    public var item: String
    public var secret: String
    public var namespace: String

    public init(clusterID: String, item: String, secret: String, namespace: String) {
        self.clusterID = clusterID
        self.item = item
        self.secret = secret
        self.namespace = namespace
    }
}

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
    /// Where on a cluster the keys came from, so they can be fetched again.
    public var source: ClusterSource?
    /// Nil for connections saved before there was a choice.
    public var showsInFinder: Bool?
    /// The "Allow changes" switch for Finder. Has no effect in the app.
    public var allowsFinderChanges: Bool?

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

    /// Milestone 0 put its one connection in Finder without a switch, so that one stays there.
    public var isInFinder: Bool { showsInFinder ?? (cluster != nil && source == nil) }

    public var isWritableInFinder: Bool { isInFinder && allowsFinderChanges == true }
    /// The location in Finder. The app never gives a cluster the name "Other".
    public var finderLocation: String { cluster ?? "Other" }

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
