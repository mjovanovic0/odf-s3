import Foundation

/// The databases, in the folder that the app and its extensions share.
public enum FinderFiles {
    private static func folder() throws -> URL {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String,
              let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { throw CocoaError(.fileNoSuchFile) }
        return url.appending(path: "Finder")
    }

    /// A cluster's name can hold any character.
    private static func name(_ location: String) -> String { Data(location.utf8).map { String(format: "%02x", $0) }.joined() }

    public static func database(_ location: String) throws -> URL {
        let name = name(location)
        return try folder().appending(path: (name.count > 180 ? String(name.prefix(150)) + "\(name.count)" : name) + ".sqlite")
    }

    /// For a location that is no longer in Finder.
    public static func remove(_ location: String) {
        guard let file = try? database(location) else { return }
        for ending in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + ending) }
    }
}

/// Opens the app at a location, a bucket, a folder or an object. Holds no keys.
public enum AppLink: Equatable, Sendable {
    case location(String)
    case place(connection: String, bucket: String?, key: String)

    /// Where an error carries its link.
    public static let key = "ODFS3Link"

    public var url: URL {
        var parts = URLComponents()
        (parts.scheme, parts.host) = ("odf-s3", "show")
        parts.queryItems = switch self {
        case .location(let name): [.init(name: "location", value: name)]
        case .place(let connection, let bucket, let key):
            [.init(name: "connection", value: connection)] + (bucket.map { [.init(name: "bucket", value: $0), .init(name: "key", value: key)] } ?? [])
        }
        return parts.url!
    }

    /// Any app can open such a link, so it only ever shows something.
    public init?(_ url: URL) {
        guard url.scheme == "odf-s3", url.host() == "show", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let location = value("location") { self = .location(location) } else if let connection = value("connection") {
            self = .place(connection: connection, bucket: value("bucket"), key: value("key") ?? "")
        } else { return nil }
    }
}
