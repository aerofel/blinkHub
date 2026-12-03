import BlinkHubCore
import Fluent
import Foundation
import NIOCore
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

extension DatabaseTests {
    /// The operator API (`/ops/v1`): service tokens, local-only access, scopes, limits, status, NOTAM search, watches.
    @Suite struct OpsAPITests {
        let clock = TestClock()

        var dependencies: Dependencies {
            var d = Dependencies()
            d.now = clock.function
            d.deviceRequestsPerMinute = 1000
            return d
        }

        static func config(_ extra: [String: String] = [:]) throws -> AppConfig {
            try TestEnvironment.config(["OPS_API_ENABLED": "true"].merging(extra) { $1 })
        }

        /// One request over a real loopback socket (the in-memory tester has no peer address, which the API refuses).
        static func call(_ app: Application, _ path: String, method: HTTPMethod = .GET, token: String?,
                         headers: HTTPHeaders = [:], json: String? = nil, inMemory: Bool = false) async throws
            -> TestingHTTPResponse {
            var all = headers
            if let token { all.add(name: "Authorization", value: "Bearer \(token)") }
            var body: ByteBuffer? = nil
            if let json {
                all.contentType = .json
                body = ByteBuffer(string: json)
            }
            var response: TestingHTTPResponse?
            let tester = try app.testing(method: inMemory ? .inMemory : .running(hostname: "127.0.0.1", port: 0))
            try await tester.test(method, path, headers: all, body: body) { response = $0 }
            return try #require(response)
        }

        static func token(_ app: Application, name: String = "local-tool", scopes: String = "read,watch", days: Int? = nil,
                          now: Date) async throws -> (id: UUID, token: String) {
            let t = try await ServiceTokenAdmin.create(name: name, scopes: scopes, expiresInDays: days, note: nil,
                                                       on: app.db, now: now)
            return (t.id, t.token)
        }

        static func errorCode(_ res: TestingHTTPResponse) throws -> String {
            try WireJSON.decoder().decode(ErrorBody.self, from: Data(buffer: res.body)).error.code
        }

        // MARK: - Switch, tokens, local only

        @Test func `The operator API does not exist unless switched on`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                let res = try await Self.call(app, "ops/v1/status", token: t.token)
                #expect(res.status == .notFound)
            }
        }

        @Test func `A service token reads the status; only its hash is stored`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                #expect(t.token.count == 43)
                let stored = try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM service_token WHERE token_sha256 = \(bind: Binary(DeviceCredentials.hash(token: t.token)))
                    """)
                #expect(stored == 1)
                try await SubData.write(app, [SubData.notam(1, at: "NWWW", published: clock.now - 3600)],
                                        now: clock.function)

                let res = try await Self.call(app, "ops/v1/status", token: t.token)
                #expect(res.status == .ok)
                let body = try WireJSON.decoder().decode(OpsStatusResponse.self, from: Data(buffer: res.body))
                #expect(body.schemaVersion == 1)
                #expect(body.feeds.map(\.name) == ["metar", "taf", "sigmet", "sigmet-gateway", "stations", "advisory"])  // NOTAMs off here
                #expect(body.feeds.first?.intervalSeconds == 120)
                #expect(body.counts["notam"] == 1)
                #expect(body.changeSeq >= 1)
                #expect(body.features.contains("watches") && body.features.contains("notam-search"))
                // Counts only: nothing about devices, apps, chats or accounts.
                let text = String(buffer: res.body)
                for word in ["device", "app\"", "chat", "account", "token"] { #expect(!text.contains(word)) }
                let used = try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM service_token WHERE last_used_at IS NOT NULL")
                #expect(used == 1)
            }
        }

        @Test func `Missing, wrong, revoked and expired tokens are refused, and device tokens are not service tokens`()
            async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let good = try await Self.token(app, now: clock.now)
                let revoked = try await Self.token(app, name: "old", now: clock.now)
                try await ServiceTokenAdmin.revoke(revoked.id, on: app.db, now: clock.now)
                let expiring = try await Self.token(app, name: "short", days: 1, now: clock.now)
                _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA,
                                           bundleID: AppAttestFixture.bundleA, allowDevelopment: false, on: app.db,
                                           now: clock.now)
                let device = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                          now: clock.now).token

                for token in [nil, "not-a-token", revoked.token, device] as [String?] {
                    let res = try await Self.call(app, "ops/v1/status", token: token)
                    #expect(res.status == .unauthorized)
                    #expect(try Self.errorCode(res) == "unauthorized")
                }
                #expect(try await Self.call(app, "ops/v1/status", token: expiring.token).status == .ok)
                clock.advance(86_401)
                #expect(try await Self.call(app, "ops/v1/status", token: expiring.token).status == .unauthorized)
                // A service token opens nothing on the app API.
                #expect(try await Self.call(app, "v1/weather?ids=NWWW", token: good.token).status == .unauthorized)
                #expect(try await Self.call(app, "ops/v1/status", token: good.token).status == .ok)
            }
        }

        @Test(arguments: ["X-Forwarded-For", "Forwarded", "X-Real-IP", "X-Forwarded-Host"])
        func `A forwarded request is refused even with a valid token`(_ header: String) async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                let res = try await Self.call(app, "ops/v1/status", token: t.token, headers: [header: "203.0.113.9"])
                #expect(res.status == .forbidden)
                #expect(try Self.errorCode(res) == "forbidden")
            }
        }

        @Test func `A request without a loopback peer is refused`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                #expect(try await Self.call(app, "ops/v1/status", token: t.token, inMemory: true).status == .forbidden)
            }
        }

        @Test func `Scopes are enforced`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let reader = try await Self.token(app, name: "reader", scopes: "read", now: clock.now)
                let watcher = try await Self.token(app, name: "watcher", scopes: "watch", now: clock.now)
                let put = try await Self.call(app, "ops/v1/watches/w1", method: .PUT, token: reader.token,
                                              json: #"{"airports":["NWWW"]}"#)
                #expect(put.status == .forbidden)
                #expect(try await Self.call(app, "ops/v1/watches", token: reader.token).status == .forbidden)
                #expect(try await Self.call(app, "ops/v1/status", token: watcher.token).status == .forbidden)
                #expect(try await Self.call(app, "ops/v1/watches", token: watcher.token).status == .ok)
            }
        }

        @Test func `The per-token rate limit answers 429 with Retry-After`() async throws {
            try await withTestApp(config: try Self.config(["OPS_REQUESTS_PER_MINUTE": "3"]), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let a = try await Self.token(app, name: "a", now: clock.now)
                let b = try await Self.token(app, name: "b", now: clock.now)
                for _ in 0 ..< 3 { #expect(try await Self.call(app, "ops/v1/status", token: a.token).status == .ok) }
                let limited = try await Self.call(app, "ops/v1/status", token: a.token)
                #expect(limited.status == .tooManyRequests)
                #expect(limited.headers.first(name: "Retry-After") != nil)
                #expect(try await Self.call(app, "ops/v1/status", token: b.token).status == .ok)  // per token
            }
        }

        @Test func `The concurrency cap counts requests in flight per key`() async {
            let c = OpsConcurrency(limit: 2)
            #expect(await c.enter("a"))
            #expect(await c.enter("a"))
            #expect(await !c.enter("a"))
            #expect(await c.enter("b"))
            await c.leave("a")
            #expect(await c.enter("a"))
        }

        // MARK: - Read handlers

        @Test func `The app read handlers answer under ops v1`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                try await SubData.write(app, [SubData.metar("NWWW", at: clock.now - 600, ceiling: 2000),
                                              SubData.notam(1, at: "NWWW", published: clock.now - 3600)],
                                        now: clock.function)
                let wx = try await Self.call(app, "ops/v1/weather?ids=NWWW", token: t.token)
                #expect(wx.status == .ok)
                #expect(try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: wx.body)).metars.count == 1)
                let notams = try await Self.call(app, "ops/v1/notams?locations=NWWW", token: t.token)
                #expect(try WireJSON.decoder().decode(NotamsResponse.self, from: Data(buffer: notams.body)).notams.count == 1)
                #expect(try await Self.call(app, "ops/v1/sigmets", token: t.token).status == .ok)
                #expect(try await Self.call(app, "ops/v1/advisories", token: t.token).status == .ok)
            }
        }

        // MARK: - NOTAM search

        func seedNotams(_ app: Application) async throws {
            let t = clock.now
            var closure = SubData.notam(1, at: "NWWW", qCode: "QMRLC", published: t - 7200)
            closure.raw = "A0001/26 NOTAMN\nA) NWWW E) RWY 11/29 CLSD DUE WIP"
            var obstacle = SubData.notam(2, at: "NWWW", qCode: "QOBCE", published: t - 3600)
            obstacle.raw = "A0002/26 NOTAMN\nA) NWWW E) CRANE ERECTED 100% HEIGHT " + String(repeating: "X", count: 900)
            var enroute = SubData.notam(3, at: "NFFF", qCode: "QWELW", fir: "NFFF", scope: "W", published: t - 600)
            enroute.raw = "A0003/26 NOTAMN\nA) NFFF E) MISSILE FIRING RWY"
            try await SubData.write(app, [closure, obstacle, enroute,
                                          SubData.notam(4, at: "NZAA", qCode: "QFAXX", fir: "NZZC", published: t - 300)],
                                    now: clock.function)
        }

        func search(_ app: Application, _ query: String, token: String) async throws -> OpsNotamSearchResponse {
            let res = try await Self.call(app, "ops/v1/notams/search?" + query, token: token)
            #expect(res.status == .ok, "\(query): \(String(buffer: res.body))")
            return try WireJSON.decoder().decode(OpsNotamSearchResponse.self, from: Data(buffer: res.body))
        }

        @Test func `NOTAM search filters by text, Q-code, location, FIR, series and publication time`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                try await seedNotams(app)
                func numbers(_ r: OpsNotamSearchResponse) -> [Int] { r.notams.map(\.id.number) }

                #expect(numbers(try await search(app, "text=rwy%20clsd", token: t.token)) == [1])
                #expect(numbers(try await search(app, "text=RWY", token: t.token)) == [3, 1])  // newest stored first
                #expect(numbers(try await search(app, "text=100%25", token: t.token)) == [2])  // % taken literally
                #expect(numbers(try await search(app, "text=10_", token: t.token)) == [])      // _ taken literally
                #expect(numbers(try await search(app, "qCode=MR", token: t.token)) == [1])
                #expect(numbers(try await search(app, "qCode=QMRLC", token: t.token)) == [1])
                #expect(numbers(try await search(app, "locations=NWWW", token: t.token)) == [2, 1])
                #expect(numbers(try await search(app, "firs=NFFF", token: t.token)) == [3])
                #expect(numbers(try await search(app, "series=A&locations=NZAA", token: t.token)) == [4])
                let since = ISOTime.format(clock.now - 1000)
                #expect(numbers(try await search(app, "publishedSince=\(since)", token: t.token)) == [4, 3])
            }
        }

        @Test func `NOTAM search pages with a cursor and cuts texts in summary`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                try await seedNotams(app)
                let first = try await search(app, "series=A&limit=3", token: t.token)
                #expect(first.notams.count == 3 && first.more)
                let cursor = try #require(first.nextCursor)
                let second = try await search(app, "series=A&limit=3&cursor=\(cursor)", token: t.token)
                #expect(second.notams.count == 1 && !second.more && second.nextCursor == nil)
                #expect(Set(first.notams.map(\.id.number) + second.notams.map(\.id.number)) == [1, 2, 3, 4])

                let summary = try await search(app, "locations=NWWW", token: t.token)
                let long = try #require(summary.notams.first { $0.id.number == 2 })
                #expect(summary.fields == "summary" && long.raw.count == OpsNotamSearchResponse.summaryChars)
                #expect(long.raw.hasSuffix("…"))
                let full = try await search(app, "locations=NWWW&fields=full", token: t.token)
                #expect(try #require(full.notams.first { $0.id.number == 2 }).raw.count > 900)
            }
        }

        @Test(arguments: ["", "limit=10", "text=ab", "text=a%20b%20c%20d%20e%20f", "qCode=Q1", "series=AB",
                          "limit=0", "limit=201", "cursor=xyz", "fields=all", "validAt=yesterday", "locations=TOOLONG"])
        func `NOTAM search refuses bad or missing filters`(_ query: String) async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t = try await Self.token(app, now: clock.now)
                let res = try await Self.call(app, "ops/v1/notams/search?" + query, token: t.token)
                #expect(res.status == .badRequest)
            }
        }

        // MARK: - Watches

        func put(_ app: Application, _ name: String, _ json: String, token: String) async throws
            -> (status: HTTPStatus, body: OpsWatchResponse?) {
            let res = try await Self.call(app, "ops/v1/watches/\(name)", method: .PUT, token: token, json: json)
            let body = res.status.code < 300
                ? try WireJSON.decoder().decode(OpsWatchResponse.self, from: Data(buffer: res.body)) : nil
            return (res.status, body)
        }

        @Test func `Watches are created, listed, replaced and deleted, per consumer`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let tool = try await Self.token(app, now: clock.now)
                let other = try await Self.token(app, name: "other", now: clock.now)
                try await seedNotams(app)

                let created = try await put(app, "pacific", """
                    {"airports":["NWWW","nfnn"],"firs":["NFFF"],"corridor":{"encoded":"_p~iF~ps|U_ulLnnqC","halfWidthNM":150},
                     "products":["notam","sigmet","vaa"],"limits":{"minCeilingFt":400,"minVisibilityM":1500}}
                    """, token: tool.token)
                #expect(created.status == .created)
                let w = try #require(created.body)
                #expect(w.created == true && w.watch.name == "pacific")
                #expect(w.watch.airports == ["NWWW", "NFNN"] && w.watch.firs == ["NFFF"])
                #expect(w.watch.corridor?.halfWidthNM == 150 && w.watch.corridor?.encoded == "_p~iF~ps|U_ulLnnqC")
                #expect(w.watch.products == ["notam", "sigmet", "vaa"] && w.watch.validUntil == nil)
                #expect(w.watch.limits == WeatherLimits(minCeilingFt: 400, minVisibilityM: 1500))
                #expect(w.watch.lastSeq == 0)
                let row = try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM subscription
                    WHERE owner_kind = 'operator' AND owner_ref = 'local-tool' AND device_id IS NULL AND flight_key = 'pacific'
                    """)
                #expect(row == 1)

                // Another consumer sees nothing of it.
                let otherList = try await Self.call(app, "ops/v1/watches", token: other.token)
                #expect(try WireJSON.decoder().decode(OpsWatchesResponse.self, from: Data(buffer: otherList.body)).watches.isEmpty)
                #expect(try await Self.call(app, "ops/v1/watches/pacific", token: other.token).status == .notFound)

                // Replacing the scope appends events for the difference: NZAA's NOTAM enters, the FIR's leaves.
                let until = ISOTime.format(clock.now + 7 * 86_400)
                let replaced = try await put(app, "pacific", #"{"airports":["NWWW","NZAA"],"validUntil":"\#(until)"}"#,
                                             token: tool.token)
                #expect(replaced.status == .ok && replaced.body?.created == false)
                #expect(replaced.body?.watch.validUntil != nil && replaced.body?.watch.corridor == nil)
                #expect((replaced.body?.watch.lastSeq ?? 0) > 0)

                let list = try await Self.call(app, "ops/v1/watches", token: tool.token)
                let watches = try WireJSON.decoder().decode(OpsWatchesResponse.self, from: Data(buffer: list.body)).watches
                #expect(watches.map(\.name) == ["pacific"])
                let one = try await Self.call(app, "ops/v1/watches/pacific", token: tool.token)
                #expect(try WireJSON.decoder().decode(OpsWatchResponse.self, from: Data(buffer: one.body)).watch.airports
                    == ["NWWW", "NZAA"])

                #expect(try await Self.call(app, "ops/v1/watches/pacific", method: .DELETE, token: tool.token).status == .noContent)
                #expect(try await Self.call(app, "ops/v1/watches/pacific", method: .DELETE, token: tool.token).status == .noContent)
                #expect(try await Self.call(app, "ops/v1/watches/pacific", token: tool.token).status == .notFound)
            }
        }

        @Test func `Watches are matched by the subscription engine and never reach the device API`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let tool = try await Self.token(app, now: clock.now)
                #expect(try await put(app, "home", #"{"airports":["NWWW"],"products":["notam"]}"#, token: tool.token).status
                    == .created)
                clock.advance(60)
                try await SubData.write(app, [SubData.notam(9, at: "NWWW", published: clock.now)], now: clock.function)
                try await SubscriptionStore.withLock(app.db, now: clock.function, hub: nil) { _ in }  // the matcher catches up
                let one = try await Self.call(app, "ops/v1/watches/home", token: tool.token)
                #expect(try WireJSON.decoder().decode(OpsWatchResponse.self, from: Data(buffer: one.body)).watch.lastSeq == 1)
                // Push only looks at device subscriptions.
                let pushable = try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM subscription s JOIN device d ON d.id = s.device_id WHERE s.owner_kind = 'device'
                    """)
                #expect(pushable == 0)
            }
        }

        @Test func `Watch input is validated and the number per consumer is capped`() async throws {
            try await withTestApp(config: try Self.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let tool = try await Self.token(app, now: clock.now)
                for (name, json) in [("ok", "{}"), ("ok", #"{"airports":["NOPE1"]}"#),
                                     ("ok", #"{"airports":["NWWW"],"products":["ufo"]}"#),
                                     ("ok", #"{"airports":["NWWW"],"validUntil":"2020-01-01T00:00:00Z"}"#),
                                     ("ok", #"{"airports":["NWWW"],"validUntil":"2100-06-01T00:00:00Z"}"#),
                                     ("bad%20name", #"{"airports":["NWWW"]}"#),
                                     (String(repeating: "x", count: 65), #"{"airports":["NWWW"]}"#)] {
                    let r = try await put(app, name, json, token: tool.token)
                    #expect(r.status == .badRequest, "\(name) \(json)")
                }
                for i in 0 ..< OpsWatchController.maxPerOwner {
                    #expect(try await put(app, "w\(i)", #"{"firs":["NFFF"]}"#, token: tool.token).status == .created)
                }
                let over = try await Self.call(app, "ops/v1/watches/one-more", method: .PUT, token: tool.token,
                                               json: #"{"firs":["NFFF"]}"#)
                #expect(over.status == .badRequest)
                #expect(try Self.errorCode(over) == "too_many_watches")
                // Replacing an existing one is still allowed.
                #expect(try await put(app, "w0", #"{"firs":["NZZO"]}"#, token: tool.token).status == .ok)
            }
        }

        // MARK: - Administration

        @Test func `ops-token create, list and revoke`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let now = Date()
                let a = try await ServiceTokenAdmin.create(name: "tool", scopes: "watch, read", expiresInDays: nil,
                                                           note: "local tool", on: app.db, now: now)
                #expect(a.scopes == "read,watch" && a.expiresAt == nil && a.token.count == 43)
                let b = try await ServiceTokenAdmin.create(name: "tool", scopes: nil, expiresInDays: 30, note: nil,
                                                           on: app.db, now: now)
                #expect(b.scopes == "read" && b.expiresAt != nil)
                for (name, scopes, days) in [("bad name", "read", nil), (nil, "read", nil), ("x", "admin", nil),
                                             ("x", "", nil), ("x", "read", 0)] as [(String?, String?, Int?)] {
                    await #expect(throws: CommandFailure.self) {
                        try await ServiceTokenAdmin.create(name: name, scopes: scopes, expiresInDays: days, note: nil,
                                                           on: app.db, now: now)
                    }
                }
                try await ServiceTokenAdmin.revoke(a.id, on: app.db, now: now)
                let listed = try await ServiceTokenAdmin.list(on: app.db)
                #expect(listed.map { $0.state(at: now) }.sorted() == ["active", "revoked"])
                #expect(listed.allSatisfy { $0.name == "tool" })
                await #expect(throws: CommandFailure.self) {
                    try await ServiceTokenAdmin.revoke(UUID(), on: app.db, now: now)
                }
            }
        }
    }
}

extension DatabaseTests.OpsAPITests {
    @Test func `OPS settings are read from the environment`() throws {
        let off = try TestEnvironment.config()
        #expect(!off.ops.enabled && off.ops.requestsPerMinute == 120)
        let on = try TestEnvironment.config(["OPS_API_ENABLED": "true", "OPS_REQUESTS_PER_MINUTE": "30"])
        #expect(on.ops.enabled && on.ops.requestsPerMinute == 30)
        #expect(throws: AppConfig.ConfigError.malformed("OPS_REQUESTS_PER_MINUTE")) {
            try TestEnvironment.config(["OPS_REQUESTS_PER_MINUTE": "0"])
        }
        #expect(throws: AppConfig.ConfigError.malformed("OPS_API_ENABLED")) {
            try TestEnvironment.config(["OPS_API_ENABLED": "maybe"])
        }
    }
}
