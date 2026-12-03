import BlinkHubCore
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// Brotli through the system library (plan §21 task 1).
struct BrotliTests {
    static var snapshotExample: Data {
        get throws {
            try Data(contentsOf: Fixture.root.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("docs/examples/snapshot.json"))
        }
    }

    @Test func `Compression round-trips and quality 11 beats quality 5`() throws {
        let plain = try Self.snapshotExample
        let q11 = try Brotli.compress(plain, quality: 11)
        let q5 = try Brotli.compress(plain, quality: 5)
        #expect(try Brotli.decompress(q11) == plain)
        #expect(try Brotli.decompress(q5) == plain)
        #expect(q11.count < q5.count)
        #expect(try Brotli.decompress(try Brotli.compress(Data())) == Data())
    }

    @Test func `A truncated or oversized stream is refused`() throws {
        let packed = try Brotli.compress(Data(repeating: 0x41, count: 100_000))
        #expect(throws: Brotli.Failure.corrupt) { try Brotli.decompress(packed.prefix(packed.count / 2)) }
        #expect(throws: Brotli.Failure.tooLarge) { try Brotli.decompress(packed, maxBytes: 1000) }
    }
}

extension DatabaseTests.SubscriptionTests {
    static func call(_ app: Application, _ method: HTTPMethod, _ path: String, token: String,
                     headers: HTTPHeaders = [:]) async throws -> TestingHTTPResponse {
        var all = headers
        all.add(name: .authorization, value: "Bearer \(token)")
        var response: TestingHTTPResponse?
        try await app.testing().test(method, path, headers: all, afterResponse: { response = $0 })
        return try #require(response)
    }

    @Test func `A bundle is the snapshot of the minute, Brotli-compressed, reused within the minute`() async throws {
        try await withTestApp(dependencies: dependencies) { app in
            let (token, other) = try await prepare(app)
            _ = try await seed(app)
            let sub = try await subscribe(app, token: token)
            let snapshot = try await Self.call(app, .GET, "v1/subscriptions/\(sub.subscriptionID)/snapshot", token: token)
            let created = try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token)
            #expect(created.status == .ok)
            let info = try Self.decode(BundleResponse.self, created)
            #expect(info.path == "bundles/\(info.bundleID)")
            #expect(info.plainSize == snapshot.body.readableBytes)
            #expect(info.digest == snapshot.headers.first(name: ResponseValidatorsMiddleware.digestHeader))

            let got = try await Self.call(app, .GET, "v1/\(info.path)", token: token)
            #expect(got.status == .ok)
            #expect(got.headers.contentType == .binary)
            #expect(got.headers.first(name: .contentEncoding) == nil)
            #expect(got.headers.first(name: .acceptRanges) == "bytes")
            #expect(got.headers.first(name: .cacheControl) == "private, max-age=3600, immutable")
            #expect(got.body.readableBytes == info.size)
            let plain = try Brotli.decompress(Data(buffer: got.body))
            #expect(plain == Data(buffer: snapshot.body))
            #expect(info.size < info.plainSize)

            // A retry in the same minute reuses the bundle; another device sees neither.
            let again = try Self.decode(BundleResponse.self,
                try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token))
            #expect(again.bundleID == info.bundleID)
            #expect(try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: other).status
                == .notFound)
            #expect(try await Self.call(app, .GET, "v1/\(info.path)", token: other).status == .notFound)
            #expect(try await Self.call(app, .GET, "v1/bundles/not-an-id", token: token).status == .badRequest)

            // The next minute's snapshot is another bundle.
            clock.advance(60)
            let next = try Self.decode(BundleResponse.self,
                try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token))
            #expect(next.bundleID != info.bundleID)
        }
    }

    @Test func `A cut download resumes with Range and If-Range`() async throws {
        try await withTestApp(dependencies: dependencies) { app in
            let (token, _) = try await prepare(app)
            _ = try await seed(app)
            let sub = try await subscribe(app, token: token)
            let info = try Self.decode(BundleResponse.self,
                try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token))
            let path = "v1/\(info.path)"
            let full = try await Self.call(app, .GET, path, token: token)
            let etag = try #require(full.headers.first(name: .eTag))
            #expect(etag.hasPrefix("\"") && etag.count == 66)  // strong: SHA-256 hex in quotes

            let head = try await Self.call(app, .GET, path, token: token, headers: ["Range": "bytes=0-99"])
            #expect(head.status == .partialContent)
            #expect(head.headers.first(name: .contentRange) == "bytes 0-99/\(info.size)")
            #expect(head.body.readableBytes == 100)
            let tail = try await Self.call(app, .GET, path, token: token,
                                           headers: ["Range": "bytes=100-", "If-Range": etag])
            #expect(tail.status == .partialContent)
            #expect(Data(buffer: head.body) + Data(buffer: tail.body) == Data(buffer: full.body))

            let stale = try await Self.call(app, .GET, path, token: token,
                                            headers: ["Range": "bytes=100-", "If-Range": "\"other\""])
            #expect(stale.status == .ok)
            #expect(stale.body.readableBytes == info.size)
            let beyond = try await Self.call(app, .GET, path, token: token, headers: ["Range": "bytes=\(info.size)-"])
            #expect(beyond.status == .rangeNotSatisfiable)
            #expect(beyond.headers.first(name: .contentRange) == "bytes */\(info.size)")
            let unchanged = try await Self.call(app, .GET, path, token: token, headers: ["If-None-Match": etag])
            #expect(unchanged.status == .notModified)
            #expect(unchanged.body.readableBytes == 0)
        }
    }

    @Test func `A bundle expires after an hour and goes with its subscription`() async throws {
        try await withTestApp(dependencies: dependencies) { app in
            let (token, _) = try await prepare(app)
            _ = try await seed(app)
            let sub = try await subscribe(app, token: token)
            let info = try Self.decode(BundleResponse.self,
                try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token))
            #expect(info.expiresAt == clock.now + 3600)
            clock.advance(3600)
            let expired = try await Self.call(app, .GET, "v1/\(info.path)", token: token)
            #expect(expired.status == .gone)
            #expect(try Self.decode(ErrorBody.self, expired).error.code == "bundle_expired")

            _ = try await Self.call(app, .POST, "v1/subscriptions/\(sub.subscriptionID)/bundle", token: token)
            #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM bundle") == 2)
            #expect(try await Self.call(app, .DELETE, "v1/subscriptions/flight-1", token: token).status == .noContent)
            #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM bundle") == 0)
        }
    }
}
