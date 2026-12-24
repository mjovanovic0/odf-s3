import Foundation
import Smithy
import SmithyHTTPAPI

/// Lets the AWS SDK send its requests through a `RequestSender`, and records each one in the request log.
///
/// Bodies are held in memory, so callers move large objects in parts: multipart uploads and ranged downloads.
struct SDKHTTPClient: HTTPClient {
    let transport: any RequestSender
    let connection: String
    let endpoint: URL
    let region: String
    let log: RequestLog?

    func send(request: HTTPRequest) async throws -> HTTPResponse {
        let destination = request.destination
        var components = URLComponents()
        components.scheme = destination.scheme.rawValue
        components.host = destination.host
        components.port = switch (destination.scheme, destination.port) {
        case (.https, 443), (.http, 80), (_, nil): nil
        case (_, let port?): Int(port)
        }
        // The path and query are already encoded and signed, so they must go out unchanged.
        components.percentEncodedPath = destination.path
        if !destination.queryItems.isEmpty {
            components.percentEncodedQueryItems = destination.queryItems.map { URLQueryItem(name: $0.name, value: $0.value) }
        }
        guard let url = components.url else { throw URLError(.badURL) }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = try await request.body.readData()
        for header in request.headers.headers {
            for value in header.value { urlRequest.addValue(value, forHTTPHeaderField: header.name) }
        }

        let start = Date.now, clock = ContinuousClock.now
        let result = await Result { try await transport.send(urlRequest) }
        if let log, let call = S3Call.current {
            var entry = RequestLogEntry(date: start, duration: clock.duration(to: .now), connection: connection,
                                        endpoint: endpoint, region: region, call: call)
            switch result {
            case .success(let (_, response)): entry.status = response.statusCode
            case .failure(let error): entry.failure = RequestLogEntry.summary(of: error)
            }
            log(entry)
        }
        if case .failure(let error as URLError) = result, error.code != .networkConnectionLost, error.code != .cancelled {
            // The SDK would try these again, and the user would wait three times as long for the same answer.
            throw NoAnswer(reason: error)
        }
        let (data, response) = try result.get()
        var headers = Headers()
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers.add(name: name, value: value) }
        }
        return HTTPResponse(headers: headers, body: .data(data),
                            statusCode: HTTPStatusCode(rawValue: response.statusCode) ?? .internalServerError)
    }
}

/// The server gave no answer at all.
struct NoAnswer: Error { var reason: URLError }

private extension Result where Failure == any Error, Success: Sendable {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
