import CFNetwork
import Foundation
import Network
import Security

/// Returns a body exactly as the server stores it.
///
/// `URLSession` always unpacks bodies sent with `Content-Encoding: gzip`. S3 treats that header as a note
/// about the object: its size, ETag and ranges all count the stored bytes. So objects that carry it are
/// read here, over a plain HTTP/1.1 exchange with the same certificate rules. One connection per request.
struct RawTransport: RequestSender {
    let trust: TrustCheck

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host(), request.httpMethod == "GET" else { throw URLError(.badURL) }
        let usesTLS = url.scheme != "http"
        let port = url.port ?? (usesTLS ? 443 : 80)
        let exchange = Exchange(host: host, port: port, trust: usesTLS ? trust : nil)
        return try await withTaskCancellationHandler {
            defer { exchange.close() }
            try await exchange.open()
            try await exchange.write(Self.head(of: request, url: url, host: host))
            return try await Self.answer(from: exchange, url: url)
        } onCancel: { exchange.close() }
    }

    private static func head(of request: URLRequest, url: URL, host: String) throws -> Data {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = parts?.percentEncodedPath ?? "/", query = parts?.percentEncodedQuery.map { "?" + $0 } ?? ""
        var lines = ["GET \(path.isEmpty ? "/" : path)\(query) HTTP/1.1"]
        var headers = request.allHTTPHeaderFields ?? [:]
        if !headers.keys.contains(where: { $0.lowercased() == "host" }) {
            headers["Host"] = host + (url.port.map { ":\($0)" } ?? "")
        }
        for (name, value) in headers where !["connection", "content-length"].contains(name.lowercased()) {
            guard !(name + value).contains(where: \.isNewline) else { throw URLError(.badURL) }
            lines.append("\(name): \(value)")
        }
        lines.append("Connection: close")
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private static func answer(from exchange: Exchange, url: URL) async throws -> (Data, HTTPURLResponse) {
        var buffer = Data()
        let end = Data("\r\n\r\n".utf8)
        var headEnd = buffer.range(of: end)
        while headEnd == nil {
            guard buffer.count < 256 * 1024, let more = try await exchange.read() else { throw URLError(.badServerResponse) }
            buffer.append(more)
            headEnd = buffer.range(of: end)
        }
        let message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
        let head = Data(buffer[..<headEnd!.upperBound])
        guard head.withUnsafeBytes({ CFHTTPMessageAppendBytes(message, $0.bindMemory(to: UInt8.self).baseAddress!, head.count) }),
              CFHTTPMessageIsHeaderComplete(message) else { throw URLError(.badServerResponse) }
        let headers = CFHTTPMessageCopyAllHeaderFields(message)?.takeRetainedValue() as? [String: String] ?? [:]
        guard let response = HTTPURLResponse(url: url, statusCode: CFHTTPMessageGetResponseStatusCode(message),
                                             httpVersion: "HTTP/1.1", headerFields: headers) else { throw URLError(.badServerResponse) }
        var body = Data(buffer[headEnd!.upperBound...])
        if response.value(forHTTPHeaderField: "Transfer-Encoding")?.lowercased().contains("chunked") == true {
            while true {
                if let whole = try unchunked(body) { return (whole, response) }
                guard let more = try await exchange.read() else { throw URLError(.networkConnectionLost) }
                body.append(more)
            }
        }
        let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
        while length.map({ body.count < $0 }) ?? true {
            guard let more = try await exchange.read() else {
                if length == nil { break }
                throw URLError(.networkConnectionLost)
            }
            body.append(more)
        }
        return (length.map { Data(body.prefix($0)) } ?? body, response)
    }

    /// Nil when the last chunk hasn't arrived yet.
    static func unchunked(_ data: Data) throws -> Data? {
        var rest = data[...], result = Data()
        while let line = rest.range(of: Data("\r\n".utf8)) {
            let size = String(decoding: rest[..<line.lowerBound], as: UTF8.self).prefix { $0 != ";" }
            guard let count = Int(size.trimmingCharacters(in: .whitespaces), radix: 16), count >= 0 else { throw URLError(.badServerResponse) }
            if count == 0 { return result }
            guard rest.endIndex - line.upperBound >= count + 2 else { return nil }
            result.append(rest[line.upperBound..<line.upperBound + count])
            rest = rest[(line.upperBound + count + 2)...]
        }
        return nil
    }
}

/// One TCP or TLS connection. All of its state is used on its own queue only.
private final class Exchange: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let found: Found
    private var timer: DispatchWorkItem?
    private var timedOut = false
    private var opening: CheckedContinuation<Void, any Error>?

    /// What the certificate check found, handed from the TLS callback.
    private final class Found: @unchecked Sendable { var problem: CertificateProblem? }

    init(host: String, port: Int, trust: TrustCheck?) {
        let queue = DispatchQueue(label: "net.jovanovich.odf-s3.raw"), found = Found()
        var tls: NWProtocolTLS.Options?
        if let trust {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, serverTrust, complete in
                let serverTrust = sec_trust_copy_ref(serverTrust).takeRetainedValue()
                SecTrustSetPolicies(serverTrust, SecPolicyCreateSSL(true, host as CFString))
                let verdict = trust.evaluate(serverTrust, host: host, port: port)
                found.problem = verdict.problem
                complete(verdict.isAllowed)
            }, queue)
            tls = options
        }
        self.queue = queue
        self.found = found
        connection = NWConnection(host: .init(host), port: .init(rawValue: UInt16(clamping: port)) ?? .https,
                                  using: NWParameters(tls: tls))
    }

    func close() { connection.cancel() }

    func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                opening = continuation
                connection.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready: opened(.success(()))
                    // Network would keep trying on its own.
                    case .waiting(let error), .failed(let error): opened(.failure(translated(error)))
                    case .cancelled: opened(.failure(timedOut ? URLError(.timedOut) : CancellationError()))
                    default: break
                    }
                }
                startTimer()
                connection.start(queue: queue)
            }
        }
    }

    private func opened(_ result: Result<Void, any Error>) {
        guard let opening else { return }
        self.opening = nil
        timer?.cancel()
        opening.resume(with: result)
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { [self] error in
                continuation.resume(with: error.map { .failure(translated($0)) } ?? .success(()))
            })
        }
    }

    /// Nil at the end of the stream.
    func read() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                startTimer()
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, _, error in
                    timer?.cancel()
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if let error { continuation.resume(throwing: translated(error)) }
                    else { continuation.resume(returning: nil) }
                }
            }
        }
    }

    private func startTimer() {
        timer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.timedOut = true
            self?.connection.cancel()
        }
        timer = item
        queue.asyncAfter(deadline: .now() + HTTPTransport.timeout, execute: item)
    }

    private func translated(_ error: NWError) -> any Error {
        if let problem = found.problem { return problem }
        if timedOut { return URLError(.timedOut) }
        return switch error {
        case .posix(.ECANCELED): CancellationError()
        case .posix(.ECONNREFUSED): URLError(.cannotConnectToHost)
        case .posix(.ENETDOWN), .posix(.ENETUNREACH): URLError(.notConnectedToInternet)
        case .dns: URLError(.cannotFindHost)
        case .tls: URLError(.secureConnectionFailed)
        default: URLError(.networkConnectionLost)
        }
    }
}
