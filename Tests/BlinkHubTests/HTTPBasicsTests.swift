import BlinkHubCore
import Crypto
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// Routes that need no database: health with the database down, errors, meta, validators.
struct HTTPBasicsTests {
    @Test func `Health answers 503 when the database is down`() async throws {
        // The default test configuration points at a closed local port unless a test database is configured.
        let config = try TestEnvironment.config(["DATABASE_PORT": "1"])
        try await withTestApp(config: config) { app in
            try await app.testing().test(.GET, "health") { res in
                #expect(res.status == .serviceUnavailable)
                #expect(res.body.string.contains("unavailable"))
            }
        }
    }

    @Test func `An unknown route answers 404 in the contract's error shape`() async throws {
        try await withTestApp { app in
            try await app.testing().test(.GET, "v1/nothing-here") { res in
                #expect(res.status == .notFound)
                let body = try WireJSON.decoder().decode(ErrorBody.self, from: Data(buffer: res.body))
                #expect(body.schemaVersion == 1)
                #expect(body.error.code == "not_found")
            }
        }
    }

    @Test func `Weather without a token answers 401 in the contract's error shape`() async throws {
        try await withTestApp(config: try TestEnvironment.config(["DATABASE_PORT": "1"])) { app in
            try await app.testing().test(.GET, "v1/weather?ids=NWWW") { res in
                #expect(res.status == .unauthorized)
                let body = try WireJSON.decoder().decode(ErrorBody.self, from: Data(buffer: res.body))
                #expect(body.error.code == "unauthorized")
            }
        }
    }

    @Test func `Meta returns the release version, or dev`() async throws {
        let config = try TestEnvironment.config(["DATABASE_PORT": "1", "BLINKHUB_VERSION": "1.2.3"])
        try await withTestApp(config: config) { app in
            try await app.testing().test(.GET, "v1/meta") { res in
                #expect(res.status == .ok)
                let meta = try WireJSON.decoder().decode(MetaResponse.self, from: Data(buffer: res.body))
                #expect(meta.version == "1.2.3")
                #expect(meta.limits.maxIDs == 300)
            }
        }
        try await withTestApp(config: try TestEnvironment.config(["DATABASE_PORT": "1"])) { app in
            try await app.testing().test(.GET, "v1/meta") { res in
                let meta = try WireJSON.decoder().decode(MetaResponse.self, from: Data(buffer: res.body))
                #expect(meta.version == "dev")
            }
        }
    }

    @Test func `A repeated request with the returned ETag answers 304 with an empty body`() async throws {
        try await withTestApp(config: try TestEnvironment.config(["DATABASE_PORT": "1"])) { app in
            var etag = ""
            try await app.testing().test(.GET, "v1/meta") { res in
                etag = try #require(res.headers.first(name: .eTag))
                #expect(etag.hasPrefix("W/\"") && etag.count == 20)
                #expect(res.headers.first(name: .cacheControl) == "private, no-cache")
                // The digest is the SHA-256 of the body as a client reads it after decompression.
                let digest = try #require(res.headers.first(name: ResponseValidatorsMiddleware.digestHeader))
                let expected = Data(SHA256.hash(data: Data(buffer: res.body))).base64EncodedString()
                #expect(digest == "sha-256=:\(expected):")
            }
            for sent in [etag, etag.dropLast() + "-gzip\"", etag.dropLast() + "-br\"", "\"other\", " + etag] {
                try await app.testing().test(.GET, "v1/meta", headers: ["If-None-Match": String(sent)]) { res in
                    #expect(res.status == .notModified, "sent \(sent)")
                    #expect(res.body.readableBytes == 0)
                    #expect(res.headers.first(name: .eTag) == etag)
                }
            }
            try await app.testing().test(.GET, "v1/meta", headers: ["If-None-Match": "W/\"0000000000000000\""]) { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test(arguments: [(["serve"], true), (["serve", "--port", "8281"], true), ([], true), (["migrate", "--yes"], false),
                      (["routes"], false), (["app", "add"], false)])
    func `Ingestion starts only for serve`(_ args: [String], _ expected: Bool) {
        #expect(isServeCommand(["blinkhub"] + args) == expected)
    }
}

extension DatabaseTests {
    @Suite struct HealthDatabaseTests {
        @Test func `Health answers 200 with the database up`() async throws {
            try await withTestApp { app in
                try await app.testing().test(.GET, "health") { res in
                    #expect(res.status == .ok)
                    #expect(res.body.string == #"{"status":"ok"}"#)
                }
            }
        }
    }
}
