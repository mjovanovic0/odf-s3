import Foundation

/// An OpenShift Route, as far as choosing an S3 endpoint needs it.
public struct Route: Equatable, Sendable {
    public var name: String
    public var host: String
    public var service: String
    public var targetPort = ""
    public var path = ""
    /// "edge", "reencrypt", "passthrough", or nil without TLS.
    public var termination: String?
    /// A router has accepted it, so it answers.
    public var isAdmitted = true
}

/// The address a claim or user names.
public enum BucketHost: Equatable, Hashable, Sendable {
    case service(name: String, namespace: String)
    /// Reachable as it is.
    case external(URL)

    /// Nil when it isn't an address at all.
    public init?(host: String, port: Int?) {
        let host = host.trimmingCharacters(in: .whitespaces).lowercased()
        // Rook sometimes writes a whole URL.
        if host.contains("://") {
            guard let url = URL(string: host), let name = url.host() else { return nil }
            self.init(host: name, port: url.port ?? (url.scheme == "http" ? 80 : 443))
            return
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !host.isEmpty, !labels.contains("") else { return nil }
        if labels.count == 3 || host.hasSuffix(".svc.cluster.local"), labels.count >= 3, labels[2] == "svc" {
            self = .service(name: String(labels[0]), namespace: String(labels[1]))
            return
        }
        var address = URLComponents()
        address.host = host
        address.scheme = port == nil || port == 443 || port == 8443 ? "https" : "http"
        address.port = port == 443 || (port == 80 && address.scheme == "http") ? nil : port
        guard let url = address.url else { return nil }
        self = .external(url)
    }
}

public enum RouteMap {
    /// The HTTPS address of the Route that leads to a service. Nil when there is none.
    public static func endpoint(for service: String, in routes: [Route]) -> URL? {
        let usable = routes.filter {
            $0.service == service && $0.isAdmitted && $0.termination != nil && $0.path.trimmingCharacters(in: ["/"]).isEmpty && !$0.host.isEmpty
                // The same service may also offer its metrics.
                && !["metrics", "mgmt", "md-"].contains(where: $0.targetPort.contains)
        }
        // With "edge" the last step inside the cluster isn't encrypted. Names keep the choice stable.
        let best = usable.min { ($0.termination == "edge" ? 1 : 0, $0.name) < ($1.termination == "edge" ? 1 : 0, $1.name) }
        return best.flatMap { URL(string: "https://\($0.host)") }
    }

    /// The host ODF gives a Route when nobody chose another, for users who may not read Routes.
    public static func usualEndpoint(for service: String, namespace: String, consoleURL: String) -> URL? {
        guard let host = URL(string: consoleURL)?.host(), let dot = host.firstIndex(of: ".") else { return nil }
        let prefix = "rook-ceph-rgw-"
        let route = service.hasPrefix(prefix) ? service.dropFirst(prefix.count) + "-secure" : service[...]
        return URL(string: "https://\(route)-\(namespace)\(host[dot...])")
    }
}
