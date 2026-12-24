import Foundation
import Security

/// Sends one request and returns the whole answer.
protocol RequestSender: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// The one HTTP client in the app. Serves both S3, through `SDKHTTPClient`, and the Kubernetes calls.
///
/// A server certificate that isn't trusted stops the TLS handshake, so nothing is sent
/// until the user has accepted it. Redirects aren't followed: a signed S3 request is only
/// valid for its own host, and a cluster token must not travel to another one.
public final class HTTPTransport: NSObject, RequestSender {
    /// How long a server may stay silent.
    public static let timeout: TimeInterval = 30

    private let delegate: Delegate
    private let session: URLSession

    /// - Parameters:
    ///   - authorities: extra trusted certificate authorities, from a kubeconfig. When given, only these
    ///     and macOS's own are trusted.
    ///   - identity: client certificate, held in memory only.
    public init(accepted: AcceptedCertificates, authorities: [SecCertificate] = [], identity: ClientIdentity? = nil) {
        delegate = Delegate(trust: TrustCheck(accepted: accepted, authorities: authorities), identity: identity)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    /// - Throws: `CertificateProblem` when the user has to decide first, otherwise `URLError`.
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        } catch let error as URLError where error.code == .cancelled && !Task.isCancelled {
            throw delegate.problem(for: request.url) ?? error
        }
    }
}

private final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let trust: TrustCheck
    let identity: ClientIdentity?
    private let lock = NSLock()
    private var problems: [String: CertificateProblem] = [:]

    init(trust: TrustCheck, identity: ClientIdentity?) {
        self.trust = trust
        self.identity = identity
    }

    func problem(for url: URL?) -> CertificateProblem? {
        guard let url, let host = url.host() else { return nil }
        let key = AcceptedCertificates.key(host: host, port: url.port ?? 443)
        return lock.withLock { problems[key] }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let serverTrust = space.serverTrust else { return (.cancelAuthenticationChallenge, nil) }
            let verdict = trust.evaluate(serverTrust, host: space.host, port: space.port)
            lock.withLock { problems[AcceptedCertificates.key(host: space.host, port: space.port)] = verdict.problem }
            return verdict.isAllowed ? (.useCredential, URLCredential(trust: serverTrust)) : (.cancelAuthenticationChallenge, nil)
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(
                identity: identity.identity,
                // An empty array crashes CFNetwork.
                certificates: identity.intermediates.isEmpty ? nil : identity.intermediates, persistence: .none))
        default:
            // Basic, NTLM and so on: hand the 401 back to the caller.
            return (.rejectProtectionSpace, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
