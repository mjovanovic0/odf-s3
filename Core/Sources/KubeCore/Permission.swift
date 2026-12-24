/// Something the user may or may not do on a cluster.
public struct Permission: Equatable, Hashable, Sendable {
    public var verb: String
    public var resource: String
    public var group = ""
    public var namespace: String?
    public var name: String?

    public init(_ verb: String, _ resource: String, group: String = "", namespace: String? = nil, name: String? = nil) {
        self.verb = verb
        self.resource = resource
        self.group = group
        self.namespace = namespace
        self.name = name
    }

    /// Such as "get secrets".
    public var action: String { "\(verb) \(resource)" }
    /// Such as "get secrets in namespace team-d".
    public var text: String { action + (namespace.map { " in namespace \($0)" } ?? " in all namespaces") }

    /// A message to send to an administrator.
    public static func request(_ missing: [Permission], user: String, server: String) -> String {
        let lines = missing.map { permission in
            "- \(permission.text)" + (permission.name.map { ", for \($0)" } ?? "") + (permission.group.isEmpty ? "" : " (API group \(permission.group))")
        }
        return """
        Please give the account \(user) these read permissions on \(server):

        \(lines.joined(separator: "\n"))

        They are needed to find S3 buckets on OpenShift Data Foundation and read their connection details.
        """
    }
}
