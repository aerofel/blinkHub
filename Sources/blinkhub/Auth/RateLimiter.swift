import Foundation
import Vapor

/// A fixed one-minute window counter per key (a device or a client address). In memory: one process per instance.
actor RateLimiter {
    nonisolated let limit: Int
    private let now: @Sendable () -> Date
    private var window: Int = 0
    private var counts: [String: Int] = [:]

    init(limit: Int, now: @escaping @Sendable () -> Date) {
        self.limit = limit
        self.now = now
    }

    /// Counts one request. Returns nil when allowed, or the seconds until the window ends.
    func hit(_ key: String) -> Int? {
        let t = now().timeIntervalSince1970
        let current = Int(t / 60)
        if current != window {
            window = current
            counts = [:]
        }
        let n = (counts[key] ?? 0) + 1
        counts[key] = n
        guard n > limit else { return nil }
        return max(1, Int((Double(current + 1) * 60 - t).rounded(.up)))
    }
}

extension Request {
    /// The client address: the first `X-Forwarded-For` entry when the peer is the local proxy (Apache removes any
    /// such header coming from the client), otherwise the peer itself.
    var clientAddress: String {
        let peer = remoteAddress?.ipAddress ?? "unknown"
        if peer == "127.0.0.1" || peer == "::1",
           let forwarded = headers.first(name: "X-Forwarded-For")?.split(separator: ",").first {
            return forwarded.trimmingCharacters(in: .whitespaces)
        }
        return peer
    }

    func limitByAddress() async throws {
        if let retry = await hub.addressLimiter.hit("addr:" + clientAddress) {
            throw APIError.tooManyRequests(retryAfter: retry)
        }
    }
}

/// 60 requests per minute per device on the authenticated routes (contract §8); `429` with `Retry-After`.
struct DeviceRateLimitMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let session = try request.auth.require(DeviceSession.self)
        if let retry = await request.hub.deviceLimiter.hit("device:" + session.deviceID.uuidString) {
            throw APIError.tooManyRequests(retryAfter: retry)
        }
        return try await next.respond(to: request)
    }
}
