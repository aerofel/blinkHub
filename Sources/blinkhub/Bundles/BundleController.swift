import BlinkHubCore
import Crypto
import Foundation
import SQLKit
import Vapor

/// Resumable snapshot bundles (plan §21 A):
///
/// - `POST /v1/subscriptions/{id}/bundle`: builds (or reuses within the minute) the Brotli-11 bundle of the current
///   snapshot and says where it is.
/// - `GET /v1/bundles/{bundleID}` (and `HEAD`): the bundle bytes, immutable for its lifetime, with a strong `ETag`,
///   single-range `206` resume, `If-Range` and `If-None-Match`. `application/octet-stream` with no
///   `Content-Encoding`: ranges count the stored bytes, and nothing on the way decodes them.
struct BundleController: RouteCollection {
    static let lifetime: TimeInterval = 3600
    static let quality: Int32 = 11
    /// Brotli 11 takes about a second of CPU for a long-haul snapshot: one at a time per process.
    static let gate = BundleGate()

    func boot(routes: any RoutesBuilder) throws {
        routes.post("subscriptions", ":id", "bundle", use: create)
        routes.get("bundles", ":bundleID", use: download)
    }

    // MARK: - Create

    func create(req: Request) async throws -> BundleResponse {
        let session = try req.auth.require(DeviceSession.self)
        let subscription = try SubscriptionController.subscriptionID(req.parameters.get("id"))
        let snapshot = try await SubscriptionController.snapshot(subscription, device: session.deviceID, req: req)
        let plain = try WireJSON.encoder().encode(snapshot)
        let plainHash = Data(SHA256.hash(data: plain))
        let sql = req.db as! any SQLDatabase
        let now = req.hub.now()

        if let row = try await sql.raw("""
            SELECT id, OCTET_LENGTH(body) AS size, expires_at FROM bundle
            WHERE subscription_id = \(bind: subscription) AND plain_sha256 = \(bind: Binary(plainHash))
              AND device_id = \(bind: session.deviceID) AND expires_at > \(bind: now)
            ORDER BY created_at DESC LIMIT 1
            """).all().first {
            return BundleResponse(bundleID: try row.decode(column: "id", as: String.self),
                                  size: try row.decode(column: "size", as: Int.self), plainSize: plain.count,
                                  digest: Self.digest(plainHash), lastSeq: snapshot.lastSeq, asOf: snapshot.asOf,
                                  expiresAt: try row.decode(column: "expires_at", as: Date.self))
        }

        await Self.gate.acquire()
        let body: Data
        do {
            body = try await req.application.threadPool.runIfActive { try Brotli.compress(plain, quality: Self.quality) }
            await Self.gate.release()
        } catch {
            await Self.gate.release()
            throw error
        }
        let id = Self.newID()
        let expires = now + Self.lifetime
        try await sql.raw("""
            INSERT INTO bundle (id, device_id, subscription_id, plain_sha256, body_sha256, plain_size, last_seq, as_of,
              body, created_at, expires_at)
            VALUES (\(bind: id), \(bind: session.deviceID), \(bind: subscription), \(bind: Binary(plainHash)),
              \(bind: Binary(Data(SHA256.hash(data: body)))), \(bind: plain.count), \(bind: snapshot.lastSeq),
              \(bind: snapshot.asOf), \(bind: Binary(body)), \(bind: now), \(bind: expires))
            """).run()
        return BundleResponse(bundleID: id, size: body.count, plainSize: plain.count, digest: Self.digest(plainHash),
                              lastSeq: snapshot.lastSeq, asOf: snapshot.asOf, expiresAt: expires)
    }

    // MARK: - Download

    func download(req: Request) async throws -> Response {
        let session = try req.auth.require(DeviceSession.self)
        guard let id = req.parameters.get("bundleID"), Self.isID(id) else {
            throw APIError.badRequest("bundleID is 32 hexadecimal characters")
        }
        let sql = req.db as! any SQLDatabase
        guard let row = try await sql.raw("""
            SELECT device_id, plain_sha256, body_sha256, body, expires_at FROM bundle WHERE id = \(bind: id)
            """).all().first, try row.decode(column: "device_id", as: UUID.self) == session.deviceID
        else { throw APIError(status: .notFound, code: "not_found", message: "no such bundle") }
        let expires = try row.decode(column: "expires_at", as: Date.self)
        let remaining = Int(expires.timeIntervalSince(req.hub.now()).rounded(.down))
        guard remaining > 0 else {
            throw APIError(status: .gone, code: "bundle_expired", message: "the bundle has expired; request a new one")
        }
        let body = try row.decode(column: "body", as: Binary.self).data
        let etag = "\"\(Self.hex(try row.decode(column: "body_sha256", as: Binary.self).data))\""

        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .eTag, value: etag)
        headers.replaceOrAdd(name: .acceptRanges, value: "bytes")
        headers.replaceOrAdd(name: .cacheControl, value: "private, max-age=\(remaining), immutable")
        headers.replaceOrAdd(name: ResponseValidatorsMiddleware.digestHeader,
                             value: Self.digest(try row.decode(column: "plain_sha256", as: Binary.self).data))

        if let candidates = req.headers.first(name: .ifNoneMatch), ResponseValidatorsMiddleware.matches(candidates, etag) {
            return Response(status: .notModified, headers: headers)
        }
        let range = ByteRange.ifRangeAllows(req.headers.first(name: .ifRange), etag: etag)
            ? ByteRange.resolve(req.headers.first(name: .range), length: body.count) : .whole
        switch range {
        case .whole:
            headers.contentType = .binary
            return Response(status: .ok, headers: headers, body: .init(data: body))
        case .partial(let start, let end):
            headers.contentType = .binary
            headers.replaceOrAdd(name: .contentRange, value: "bytes \(start)-\(end)/\(body.count)")
            return Response(status: .partialContent, headers: headers, body: .init(data: body.subdata(in: start ..< end + 1)))
        case .unsatisfiable:
            var error = APIError(status: .rangeNotSatisfiable, code: "range_not_satisfiable",
                                 message: "the range is outside the bundle")
            error.headers.replaceOrAdd(name: .contentRange, value: "bytes */\(body.count)")
            throw error
        }
    }

    // MARK: - Helpers

    static func digest(_ hash: Data) -> String { "sha-256=:\(hash.base64EncodedString()):" }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        return hex(Data((0 ..< 16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func isID(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}

/// One bundle compression at a time: waiters queue in order.
actor BundleGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

extension BundleResponse: Content {}
