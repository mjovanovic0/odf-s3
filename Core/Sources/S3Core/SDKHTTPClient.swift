import Foundation
import Smithy
import SmithyHTTPAPI

/// Lets the AWS SDK send its requests through `HTTPTransport`.
///
/// Bodies are held in memory, so callers move large objects in parts: multipart uploads and ranged downloads.
struct SDKHTTPClient: HTTPClient {
    let transport: HTTPTransport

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

        let (data, response) = try await transport.send(urlRequest)
        var headers = Headers()
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers.add(name: name, value: value) }
        }
        return HTTPResponse(headers: headers, body: .data(data),
                            statusCode: HTTPStatusCode(rawValue: response.statusCode) ?? .internalServerError)
    }
}
