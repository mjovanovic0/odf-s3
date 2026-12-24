import Foundation

/// The database, in the folder that the app and its extensions share.
public enum FinderFiles {
    /// All buckets are in one location. macOS shows it as "ODF S3" in the sidebar.
    public static let location = "buckets"

    public static func database() throws -> URL {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String,
              let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { throw CocoaError(.fileNoSuchFile) }
        return url.appending(path: "Finder/\(location).sqlite")
    }

    /// For a location that is no longer in Finder. Also removes the databases of older versions.
    public static func remove() {
        guard let folder = try? database().deletingLastPathComponent() else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Opens the app, at a bucket, a folder or an object. Holds no keys.
public enum AppLink: Equatable, Sendable {
    case app
    case place(connection: String, bucket: String?, key: String)

    /// Where an error carries its link.
    public static let key = "ODFS3Link"

    public var url: URL {
        var parts = URLComponents()
        (parts.scheme, parts.host) = ("odf-s3", "show")
        parts.queryItems = switch self {
        case .app: nil
        case .place(let connection, let bucket, let key):
            [.init(name: "connection", value: connection)] + (bucket.map { [.init(name: "bucket", value: $0), .init(name: "key", value: key)] } ?? [])
        }
        return parts.url!
    }

    /// Any app can open such a link, so it only ever shows something.
    public init?(_ url: URL) {
        guard url.scheme == "odf-s3", url.host() == "show" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        self = value("connection").map { .place(connection: $0, bucket: value("bucket"), key: value("key") ?? "") } ?? .app
    }
}
