import Foundation

/// Receives every S3 request the app sends, retries included.
public typealias RequestLog = @Sendable (RequestLogEntry) -> Void

/// The S3 operation a request belongs to. Set around each SDK call, and read where the request is sent.
public struct S3Call: Codable, Sendable, Equatable {
    @TaskLocal static var current: S3Call?

    public var operation: String
    public var bucket: String?
    /// The key, or the prefix of a listing.
    public var target: String
    /// Further AWS CLI options, in order.
    var options: [String] = []
}

/// One request. Built from the operation's own values, never from headers or the signed URL,
/// so it can't hold a key or a signature.
public struct RequestLogEntry: Codable, Sendable, Identifiable, Equatable {
    public private(set) var id = UUID()
    public var date: Date
    public var duration: Duration
    public var connection: String
    public var endpoint: URL
    public var region: String
    public var call: S3Call
    public var status: Int?
    /// Set when no answer arrived.
    public var failure: String?
    public var isFromAssistant = false

    public var isError: Bool { failure.map { $0 != Self.cancelled } ?? false || (status ?? 0) >= 400 }

    public var statusText: String {
        guard let status else { return failure ?? "" }
        let names = [301: "Moved", 307: "Redirected", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                     405: "Not Allowed", 409: "Conflict", 412: "Changed", 416: "Bad Range", 429: "Too Many Requests",
                     500: "Server Error", 501: "Not Supported", 502: "Bad Gateway", 503: "Unavailable", 504: "Gateway Timeout"]
        return names[status].map { "\(status) \($0)" } ?? "\(status)"
    }

    private static let cancelled = "Cancelled"

    static func summary(of error: any Error) -> String {
        switch error {
        case let problem as CertificateProblem:
            switch problem.issues.first {
            case .changed: "Certificate changed"
            case .expired, .notYetValid: "Certificate not valid today"
            case .wrongHost: "Certificate for another host"
            default: "Certificate not trusted"
            }
        case is CancellationError: cancelled
        case let error as URLError where error.code == .cancelled: cancelled
        case let error as URLError: S3Problem.Unreachable(error).label
        default: "Failed"
        }
    }

    /// The same request for the AWS command line, without keys.
    public var awsCLI: String {
        var words = ["aws", "s3api", Self.command(call.operation)]
        if let bucket = call.bucket { words += ["--bucket", bucket] }
        words += call.options
        if !(endpoint.host() ?? "").hasSuffix(".amazonaws.com") { words += ["--endpoint-url", endpoint.absoluteString] }
        words += ["--region", region]
        return words.map(Self.quoted).joined(separator: " ")
    }

    /// "ListObjectsV2" to "list-objects-v2".
    static func command(_ operation: String) -> String {
        operation.reduce(into: "") { text, letter in
            if letter.isUppercase, !text.isEmpty { text += "-" }
            text += letter.lowercased()
        }
    }

    /// For a shell.
    public static func quoted(_ word: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=,@%+")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
