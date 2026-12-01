import Vapor

/// An error with the contract's code; `ContractErrorMiddleware` renders it as `{ schemaVersion, error: { code,
/// message } }`.
struct APIError: AbortError, Sendable {
    var status: HTTPResponseStatus
    var code: String
    var message: String
    var headers: HTTPHeaders = [:]

    var reason: String { message }

    static func badRequest(_ message: String, code: String = "bad_request") -> APIError {
        APIError(status: .badRequest, code: code, message: message)
    }

    static func unauthorized(_ message: String = "authentication required", code: String = "unauthorized")
        -> APIError {
        APIError(status: .unauthorized, code: code, message: message)
    }

    static func tooManyRequests(retryAfter seconds: Int) -> APIError {
        APIError(status: .tooManyRequests, code: "rate_limited", message: "too many requests",
                 headers: ["Retry-After": String(seconds)])
    }

    static func tryLater(_ message: String) -> APIError {
        APIError(status: .serviceUnavailable, code: "try_later", message: message, headers: ["Retry-After": "300"])
    }
}
