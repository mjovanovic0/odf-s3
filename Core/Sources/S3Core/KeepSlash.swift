import ClientRuntime
import Smithy
import SmithyHTTPAPI

/// The SDK drops a "/" at the end of a key when it adds the key to the endpoint. The request would then read, write
/// or delete another object: "logs" instead of "logs/". This puts the slash back before the request is signed.
struct KeepSlash: HttpInterceptorProvider {
    func create<InputType, OutputType>() -> any Interceptor<InputType, OutputType, HTTPRequest, HTTPResponse> { Restore<InputType, OutputType>() }

    private struct Restore<InputType, OutputType>: Interceptor {
        typealias RequestType = HTTPRequest
        typealias ResponseType = HTTPResponse

        func modifyBeforeSigning(context: some MutableRequest<InputType, HTTPRequest>) async throws {
            let request = context.getRequest(), wanted = context.getAttributes().path
            guard wanted.count > 1, wanted.hasSuffix("/"), !request.path.hasSuffix("/") else { return }
            context.updateRequest(updated: request.toBuilder().withPath(request.path + "/").build())
        }
    }
}
