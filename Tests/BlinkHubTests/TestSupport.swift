import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// Fixtures under `Tests/Fixtures/`, found from this file's path.
enum Fixture {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func data(_ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }
}

/// The test environment: the process environment, plus `.env.testing` at the package root when it exists. Database
/// tests run only when `DATABASE_HOST` is set by either.
enum TestEnvironment {
    static let values: [String: String] = {
        var values: [String: String] = [:]
        let file = Fixture.root.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".env.testing")
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            for line in text.split(separator: "\n") where !line.hasPrefix("#") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { values[String(parts[0])] = String(parts[1]) }
            }
        }
        for (k, v) in ProcessInfo.processInfo.environment { values[k] = v }
        return values
    }()

    static var hasDatabase: Bool { !(values["DATABASE_HOST"] ?? "").isEmpty }

    /// A complete configuration: the test database when there is one, otherwise a closed local port.
    static func config(_ overrides: [String: String] = [:]) throws -> AppConfig {
        var env: [String: String] = [
            "DATABASE_HOST": "127.0.0.1", "DATABASE_PORT": "1", "DATABASE_NAME": "none",
            "DATABASE_USERNAME": "none", "DATABASE_PASSWORD": "none",
            "BLINKHUB_PORT": "8281", "BLINKHUB_PUBLIC_BASE_URL": "http://127.0.0.1:8281/v1",
            "HTTP_USER_AGENT": "blinkHub-tests", "LOG_LEVEL": "warning", "INGEST_ENABLED": "false",
        ]
        if hasDatabase {
            for key in ["DATABASE_HOST", "DATABASE_PORT", "DATABASE_NAME", "DATABASE_USERNAME", "DATABASE_PASSWORD"] {
                env[key] = values[key]
            }
        }
        env.merge(overrides) { $1 }
        return try AppConfig.load(from: env)
    }
}

/// A clock that tests move by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    /// 2026-12-01T07:15:00Z, the time the AWC fixtures were recorded.
    static let fixtureTime = Date(timeIntervalSince1970: 1_796_109_300)

    init(_ start: Date = TestClock.fixtureTime) { current = start }

    var now: Date { locked { current } }

    func advance(_ seconds: TimeInterval) { locked { current += seconds } }

    func set(_ date: Date) { locked { current = date } }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var function: @Sendable () -> Date { { [self] in self.now } }
}

/// Runs `body` with a configured application, shut down afterwards.
@discardableResult
func withTestApp<T>(config: AppConfig? = nil, dependencies: Dependencies = Dependencies(),
                    _ body: (Application) async throws -> T) async throws -> T {
    var deps = dependencies
    deps.startIngestion = false
    let app = try await Application.make(.testing)
    do {
        try await configure(app, config: config ?? TestEnvironment.config(), dependencies: deps)
        let result = try await body(app)
        try await app.asyncShutdown()
        return result
    } catch {
        try? await app.asyncShutdown()
        throw error
    }
}

/// Every test that touches the database lives in an extension of this suite: one database, so one test at a time.
@Suite(.serialized, .enabled(if: TestEnvironment.hasDatabase, "needs DATABASE_HOST (or .env.testing)"))
struct DatabaseTests {}

enum TestDatabase {
    /// Migrates the test database and empties every table, so each test starts from the same state.
    static func reset(_ app: Application) async throws {
        try await app.autoMigrate()
        let sql = app.db as! any SQLDatabase
        for table in ["service_token", "bundle", "subscription_event", "subscription", "telegram_watch", "telegram_chat", "advisory",
                      "device_token", "device", "attested_key", "attest_challenge", "apns_key", "app", "notam", "sigmet", "taf",
                      "metar", "product_payload", "product", "ingestion_run", "feed_state", "worker_state",
                      "watch_location", "location"] {
            try await sql.raw("DELETE FROM \(ident: table)").run()
        }
        try await sql.raw("UPDATE writer_state SET change_seq = 0 WHERE name = 'products'").run()
    }

    static func count(_ app: Application, _ query: SQLQueryString) async throws -> Int {
        let sql = app.db as! any SQLDatabase
        let row = try await sql.raw(query).all().first
        return try row?.decode(column: "n", as: Int.self) ?? 0
    }
}

/// An upstream that serves fixture bytes by URL suffix and records the validators it was sent.
final class StubUpstream: Upstream, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var etags: [String: String] = [:]
    private(set) var requests: [(url: String, validators: Validators)] = []
    private var _failure: (any Error)?
    var failure: (any Error)? {
        get { locked { _failure } }
        set { locked { _failure = newValue } }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func serve(_ suffix: String, _ data: Data, etag: String? = nil) {
        locked {
            files[suffix] = data
            etags[suffix] = etag
        }
    }

    func fetch(_ url: String, validators: Validators, maxBytes: Int) async throws -> UpstreamResult {
        try locked {
            requests.append((url, validators))
            if let failure = _failure { throw failure }
            guard let (suffix, data) = files.first(where: { url.hasSuffix($0.key) }) else {
                throw UpstreamError.status(404)
            }
            let etag = etags[suffix]
            if let etag, validators.etag == etag { return .notModified }
            return .body(data, status: 200, validators: Validators(etag: etag, lastModified: nil))
        }
    }
}
