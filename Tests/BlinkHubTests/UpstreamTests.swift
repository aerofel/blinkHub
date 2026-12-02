import AsyncHTTPClient
import Foundation
import NIOCore
import Testing
import Vapor

@testable import blinkhub

struct UpstreamTests {
    /// Counts calls; fails the first `failures` of them with `error`.
    final class Flaky: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let failures: Int
        let error: any Error

        init(failures: Int, error: any Error) {
            self.failures = failures
            self.error = error
        }

        var calls: Int { lock.withLock { count } }

        func call() throws -> String {
            let n = lock.withLock { count += 1; return count }
            if n <= failures { throw error }
            return "ok"
        }
    }

    struct StreamClosed: Error {}

    @Test func `A transport error is retried once, an HTTP status error is not`() async throws {
        let once = Flaky(failures: 1, error: StreamClosed())
        #expect(try await HTTPUpstream.retryingOnce(pause: .milliseconds(1)) { try once.call() } == "ok")
        #expect(once.calls == 2)

        let twice = Flaky(failures: 2, error: StreamClosed())
        await #expect(throws: StreamClosed.self) {
            try await HTTPUpstream.retryingOnce(pause: .milliseconds(1)) { try twice.call() }
        }
        #expect(twice.calls == 2)

        let status = Flaky(failures: 1, error: UpstreamError.status(503))
        await #expect(throws: UpstreamError.status(503)) {
            try await HTTPUpstream.retryingOnce(pause: .milliseconds(1)) { try status.call() }
        }
        #expect(status.calls == 1)
    }

    @Test func `Conditional headers are sent and a 304 is handled`() async throws {
        let server = try await Application.make(.testing)
        server.http.server.configuration.hostname = "127.0.0.1"
        server.http.server.configuration.port = 0
        let lastModified = "Tue, 01 Dec 2026 07:14:07 GMT"
        server.get("file") { req -> Response in
            let headers = req.headers
            if headers.first(name: "If-None-Match") == "\"abc\"",
               headers.first(name: "If-Modified-Since") == lastModified,
               headers.first(name: "User-Agent") == "blinkHub-tests" {
                return Response(status: .notModified)
            }
            return Response(status: .ok, headers: ["ETag": "\"abc\"", "Last-Modified": lastModified],
                            body: .init(string: "payload"))
        }
        server.get("big") { _ in String(repeating: "x", count: 10_000) }
        server.get("gone") { _ -> Response in Response(status: .notFound) }
        try server.server.start()
        do {
            let port = try #require(server.http.server.shared.localAddress?.port)
            let upstream = HTTPUpstream(userAgent: "blinkHub-tests")
            let base = "http://127.0.0.1:\(port)"

            let first = try await upstream.fetch("\(base)/file", validators: Validators(), maxBytes: 1000)
            guard case .body(let data, let status, let validators) = first else {
                Issue.record("expected a body")
                throw CancellationError()
            }
            #expect(String(decoding: data, as: UTF8.self) == "payload")
            #expect(status == 200)
            #expect(validators.etag == "\"abc\"")
            #expect(validators.lastModified.map(HTTPDate.format) == lastModified)

            let second = try await upstream.fetch("\(base)/file", validators: validators, maxBytes: 1000)
            #expect(second == .notModified)

            await #expect(throws: (any Error).self) {
                try await upstream.fetch("\(base)/big", validators: Validators(), maxBytes: 100)
            }
            await #expect(throws: UpstreamError.status(404)) {
                try await upstream.fetch("\(base)/gone", validators: Validators(), maxBytes: 100)
            }
        } catch {
            await server.server.shutdown()
            try await server.asyncShutdown()
            throw error
        }
        await server.server.shutdown()
        try await server.asyncShutdown()
    }

    @Test func `A gzip fixture inflates and a truncated one throws`() throws {
        let gz = try Fixture.data("gzip/sample.txt.gz")
        let plain = try Fixture.data("gzip/sample.txt")
        #expect(try Gunzip.inflate(gz) == plain)
        #expect(throws: Gunzip.Failure.truncated) { try Gunzip.inflate(gz.prefix(gz.count - 12)) }
        #expect(throws: Gunzip.Failure.self) { try Gunzip.inflate(Data("not gzip at all".utf8)) }
        let big = try Fixture.data("awc/metars.cache.csv.gz")
        #expect(throws: Gunzip.Failure.tooLarge) { try Gunzip.inflate(big, maxBytes: 1000) }
        #expect(try Gunzip.inflate(big) == (try Fixture.data("awc/metars.cache.csv")))
    }

    @Test(arguments: ["Tue, 01 Dec 2026 07:14:07 GMT", "Thu, 29 Feb 2024 23:59:59 GMT"])
    func `HTTP dates round-trip`(_ text: String) throws {
        #expect(HTTPDate.format(try #require(HTTPDate.parse(text))) == text)
    }
}
