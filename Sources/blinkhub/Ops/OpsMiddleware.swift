import Vapor

/// The operator API is for tools on the same machine. Refused (`403`): a peer that is not a loopback address, and any
/// request carrying a forwarding header. Apache adds `X-Forwarded-For` to everything it proxies, so even a future
/// careless proxy rule cannot open `/ops/v1` to the internet.
struct OpsLocalOnlyMiddleware: AsyncMiddleware {
    static let forwardingHeaders = ["X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto", "X-Forwarded-Server",
                                    "X-Real-IP", "Forwarded"]

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let peer = request.remoteAddress?.ipAddress ?? ""
        guard AppConfig.isLoopback(peer) || peer.hasPrefix("::ffff:127."),
              !Self.forwardingHeaders.contains(where: { request.headers.contains(name: $0) })
        else {
            throw APIError(status: .forbidden, code: "forbidden", message: "the operator API is local only")
        }
        return try await next.respond(to: request)
    }
}

/// Per service token: `OPS_REQUESTS_PER_MINUTE` requests a minute and at most `OpsConcurrency.limit` in flight, both
/// separate from the device limits, so operator use cannot starve app clients. `429` with `Retry-After`.
struct OpsLimitMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let session = try request.auth.require(ServiceSession.self)
        let key = session.tokenID.uuidString
        if let retry = await request.hub.opsLimiter.hit(key) {
            throw APIError.tooManyRequests(retryAfter: retry)
        }
        guard await request.hub.opsConcurrency.enter(key) else {
            throw APIError.tooManyRequests(retryAfter: 1)
        }
        do {
            let response = try await next.respond(to: request)
            await request.hub.opsConcurrency.leave(key)
            return response
        } catch {
            await request.hub.opsConcurrency.leave(key)
            throw error
        }
    }
}

/// Requests in flight per key.
actor OpsConcurrency {
    nonisolated let limit: Int
    private var inFlight: [String: Int] = [:]

    init(limit: Int = 4) { self.limit = limit }

    func enter(_ key: String) -> Bool {
        let n = inFlight[key] ?? 0
        guard n < limit else { return false }
        inFlight[key] = n + 1
        return true
    }

    func leave(_ key: String) {
        let n = (inFlight[key] ?? 1) - 1
        inFlight[key] = n > 0 ? n : nil
    }
}

/// The token must carry `scope` (`403` otherwise).
struct OpsScopeMiddleware: AsyncMiddleware {
    let scope: OpsScope

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let session = try request.auth.require(ServiceSession.self)
        guard session.scopes.contains(scope) else {
            throw APIError(status: .forbidden, code: "forbidden", message: "this token lacks the '\(scope.rawValue)' scope")
        }
        return try await next.respond(to: request)
    }
}
