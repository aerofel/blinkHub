import BlinkHubCore
import Vapor

/// Turns every error into the contract's error body with its status code (contract §2). Internal errors are logged
/// and answered without detail.
struct ContractErrorMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch {
            return Self.response(for: error, request: request)
        }
    }

    static func response(for error: any Error, request: Request) -> Response {
        let status: HTTPResponseStatus
        let code: String
        let message: String
        var headers: HTTPHeaders = [:]
        switch error {
        case let e as APIError:
            status = e.status
            code = e.code
            message = e.message
            headers = e.headers
        case let e as any AbortError:
            status = e.status
            code = defaultCode(for: e.status)
            message = e.status.code >= 500 ? "internal error" : e.reason
            headers = e.headers
        case is DecodingError:
            status = .badRequest
            code = "bad_request"
            message = "malformed request body"
        default:
            status = .internalServerError
            code = "internal"
            message = "internal error"
        }
        if status.code >= 500 {
            request.logger.error("\(request.method) \(request.url.path) failed: \(String(reflecting: error))")
        }
        headers.contentType = .json
        let body = ErrorBody(code: code, message: message)
        let data = (try? WireJSON.encoder().encode(body)) ?? Data()
        return Response(status: status, headers: headers, body: .init(data: data))
    }

    static func defaultCode(for status: HTTPResponseStatus) -> String {
        switch status.code {
        case 400: "bad_request"
        case 401: "unauthorized"
        case 403: "forbidden"
        case 404: "not_found"
        case 405: "method_not_allowed"
        case 409: "conflict"
        case 410: "gone"
        case 413: "payload_too_large"
        case 429: "rate_limited"
        case 503: "unavailable"
        default: status.code >= 500 ? "internal" : "error"
        }
    }
}
