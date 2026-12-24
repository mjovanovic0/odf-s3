import AWSClientRuntime
import ClientRuntime
import Foundation

/// A failed S3 call, sorted by what the user can do about it. `CertificateProblem` and
/// `CancellationError` are thrown as they are.
public struct S3Problem: Error, Equatable, Sendable {
    public enum Unreachable: Equatable, Sendable {
        case unknownHost, refused, timedOut, offline, noTLS, dropped, other(String)

        public init(_ error: URLError) {
            self = switch error.code {
            case .cannotFindHost, .dnsLookupFailed: .unknownHost
            case .cannotConnectToHost: .refused
            case .timedOut: .timedOut
            case .notConnectedToInternet: .offline
            case .secureConnectionFailed: .noTLS
            case .networkConnectionLost, .badServerResponse: .dropped
            default: .other(error.localizedDescription)
            }
        }

        public var label: String {
            switch self {
            case .unknownHost: "Host name not found"
            case .refused: "Connection refused"
            case .timedOut: "Timed out"
            case .offline: "No network connection"
            case .noTLS: "No secure connection"
            case .dropped: "Connection dropped"
            case .other(let text): text
            }
        }
    }

    public enum Kind: Equatable, Sendable {
        case unreachable(Unreachable)
        case keysRejected
        case clockDiffers
        /// The keys are fine, but may not do this.
        case denied
        case noSuchBucket
        case notFound
        /// With the right region, when the server names it.
        case wrongRegion(String?)
        /// The object changed while it was read, or the file while it was uploaded.
        case changed
        case notSupported
        case busy
        case other
    }

    public var kind: Kind
    public var operation: String
    public var bucket: String?
    public var target = ""
    public var host: String
    public var port: Int
    public var status: Int?
    public var code: String?
    public var message: String?
    public var requestID: String?

    /// One line, such as "403 AccessDenied on ListObjectsV2".
    public var summary: String {
        if case .unreachable(let cause) = kind { return "\(cause.label): \(host), port \(port)" }
        let what = [status.map(String.init), code].compactMap { $0 }.joined(separator: " ")
        return (what.isEmpty ? message ?? "Failed" : what) + " on \(operation)"
    }

    /// For the clipboard. Holds no keys.
    public var report: String {
        [summary, message, "Server: \(host):\(port)", bucket.map { "Bucket: \($0)" }, target.isEmpty ? nil : "Key or prefix: \(target)",
         requestID.map { "Request ID: \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }

    static func kind(status: Int?, code: String?, operation: String) -> Kind {
        switch code {
        case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken": .keysRejected
        case "RequestTimeTooSkewed": .clockDiffers
        case "AccessDenied", "AllAccessDisabled": .denied
        case "NoSuchBucket": .noSuchBucket
        case "NoSuchKey": .notFound
        case "PermanentRedirect", "AuthorizationHeaderMalformed", "IllegalLocationConstraintException": .wrongRegion(nil)
        case "PreconditionFailed": .changed
        case "NotImplemented": .notSupported
        case "NoSuchUpload": .other
        case "SlowDown": .busy
        default:
            switch status {
            case 301, 307: .wrongRegion(nil)
            case 401: .keysRejected
            case 403: .denied
            // HEAD answers have no body, so there is only the status to go by.
            case 404: operation == "HeadObject" ? .notFound : .noSuchBucket
            case 412: .changed
            case 501: .notSupported
            case 429, 503: .busy
            default: .other
            }
        }
    }

    /// Sorts any error thrown by the SDK. Returns errors that already have a meaning unchanged.
    static func sorted(_ error: any Error, call: S3Call, host: String, port: Int) -> any Error {
        func problem(_ kind: Kind) -> S3Problem {
            S3Problem(kind: kind, operation: call.operation, bucket: call.bucket, target: call.target, host: host, port: port)
        }
        switch error {
        case is CertificateProblem, is CancellationError, is S3Problem: return error
        case let error as NoAnswer: return problem(.unreachable(.init(error.reason)))
        case let error as URLError: return error.code == .cancelled ? CancellationError() : problem(.unreachable(.init(error)))
        default: break
        }
        let response = (error as? HTTPError)?.httpResponse, service = error as? AWSServiceError
        let status = response?.statusCode.rawValue
        // HEAD errors get a made-up code from the SDK, such as "NotFound" or "UnknownError".
        let code = call.operation.hasPrefix("Head") ? nil : service?.errorCode
        var result = problem(kind(status: status, code: code, operation: call.operation))
        if case .wrongRegion = result.kind { result.kind = .wrongRegion(response?.headers.value(for: "x-amz-bucket-region")) }
        result.status = status
        result.code = code
        result.message = service?.message ?? (response == nil ? error.localizedDescription : nil)
        result.requestID = service?.requestID
        return result
    }
}
