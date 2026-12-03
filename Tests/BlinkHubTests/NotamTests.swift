import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// A provider stand-in: a token endpoint, the full-load content path and file, and a delta answer.
final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [OutboundRequest] = []
    private var _full = Data()
    private var _delta = Data(#"{"status":"Success","data":{"geojson":[]}}"#.utf8)
    private var _queryStatus = 200
    private var _expiredTokens: Set<String> = []
    private var issued = 0

    var requests: [OutboundRequest] { locked { _requests } }
    var full: Data { get { locked { _full } } set { locked { _full = newValue } } }
    var delta: Data { get { locked { _delta } } set { locked { _delta = newValue } } }
    var queryStatus: Int { get { locked { _queryStatus } } set { locked { _queryStatus = newValue } } }
    func expire(_ token: String) { locked { _ = _expiredTokens.insert(token) } }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func send(_ r: OutboundRequest) async throws -> OutboundResponse {
        try locked {
            _requests.append(r)
            if r.method == .POST {
                issued += 1
                return OutboundResponse(status: 200, headers: [], body: Data(#"{"access_token":"tok-\#(issued)","token_type":"BearerToken","expires_in":"1799"}"#.utf8))
            }
            let auth = r.headers.first { $0.0 == "Authorization" }?.1 ?? ""
            if _expiredTokens.contains(String(auth.dropFirst(7))) {
                return OutboundResponse(status: 401, headers: [], body: Data())
            }
            guard _queryStatus == 200 else {
                return OutboundResponse(status: _queryStatus, headers: [("x-request-id", "req-1")], body: Data())
            }
            if r.url.contains("/content/") { return OutboundResponse(status: 200, headers: [], body: _full) }
            if r.url.contains("allowRedirect=false") {
                return OutboundResponse(status: 200, headers: [], body: try Fixture.data("nms/content-path.json"))
            }
            if r.url.contains("lastUpdatedDate=") { return OutboundResponse(status: 200, headers: [], body: _delta) }
            return OutboundResponse(status: 404, headers: [], body: Data())
        }
    }
}

enum NMSTest {
    static let env = ["NMS_ENABLED": "true", "NMS_AUTH_URL": "https://auth.example.test/v1/auth/token",
                      "NMS_BASE_URL": "https://api.example.test/nmsapi/v1", "NMS_CLIENT_ID": "test-id",
                      "NMS_CLIENT_SECRET": "test-secret"]
    /// After the recorded deltas, so that their cancellation times are in the past.
    static let time = Date(timeIntervalSince1970: 1_796_115_600)  // 2026-12-01T09:00:00Z

    static func config() throws -> AppConfig { try TestEnvironment.config(env) }

    static func client(_ transport: StubTransport, clock: TestClock) throws -> NMSClient {
        try #require(NMSClient(config: try config().nms, transport: transport, now: clock.function))
    }

    /// A provider feature built by hand.
    static func feature(id: String, text: String, location: String, issued: String = "2026-12-01T08:50:00Z",
                        end: String = "PERM", cancelled: String? = nil, updated: String? = nil) -> [String: Any] {
        var notam: [String: Any] = ["id": id, "icaoLocation": location, "location": location, "issued": issued,
                                    "effectiveStart": issued, "effectiveEnd": end,
                                    "lastUpdated": updated ?? issued, "classification": "INTL"]
        if let cancelled { notam["cancelationDate"] = cancelled }
        return ["type": "Feature",
                "geometry": ["type": "GeometryCollection", "geometries": [["type": "Point", "coordinates": [166.2, -22.0]]]],
                "properties": ["coreNOTAMData": ["notam": notam, "notamTranslation": [["type": "ICAO", "formattedText": text]]]]]
    }

    static func inEffectCount() throws -> Int {
        try NMSGeoJSON.parseFullLoad(try Fixture.data("nms/full-load.json")).records
            .filter { NotamIngest.inEffect($0, now: time) }.count
    }

    static func deltaBody(_ features: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["status": "Success", "data": ["geojson": features]])
    }

    static func fullFixtureGz(dropping: Set<String> = []) throws -> Data {
        var list = try #require(try JSONSerialization.jsonObject(with: try Fixture.data("nms/full-load.json")) as? [[String: Any]])
        list.removeAll { f in
            let n = ((f["properties"] as? [String: Any])?["coreNOTAMData"] as? [String: Any])?["notam"] as? [String: Any]
            return dropping.contains(n?["id"] as? String ?? "")
        }
        return TestGzip.compress(try JSONSerialization.data(withJSONObject: list))
    }
}

struct NMSClientTests {
    let transport = StubTransport()
    let clock = TestClock(NMSTest.time)

    @Test func `The token is reused, and renewed once on 401`() async throws {
        let client = try NMSTest.client(transport, clock: clock)
        _ = try await client.delta(since: clock.now - 300)
        _ = try await client.delta(since: clock.now - 300)
        #expect(transport.requests.filter { $0.method == .POST }.count == 1)
        transport.expire("tok-1")
        _ = try await client.delta(since: clock.now - 300)
        #expect(transport.requests.filter { $0.method == .POST }.count == 2)
        let last = try #require(transport.requests.last)
        #expect(last.headers.contains { $0 == ("Authorization", "Bearer tok-2") })
        #expect(last.headers.contains { $0 == ("nmsResponseFormat", "GEOJSON") })
        #expect(last.url == "https://api.example.test/nmsapi/v1/notams?classification=INTERNATIONAL&lastUpdatedDate=2026-12-01T08:55:00Z")
        // The token request carries the credentials as Basic, the grant as a form.
        let post = try #require(transport.requests.first { $0.method == .POST })
        #expect(post.headers.contains { $0 == ("Authorization", "Basic \(Data("test-id:test-secret".utf8).base64EncodedString())") })
        #expect(post.body == Data("grant_type=client_credentials".utf8))
    }

    @Test func `A second 401 fails without a third token`() async throws {
        let client = try NMSTest.client(transport, clock: clock)
        transport.queryStatus = 401
        await #expect(throws: NMSError.status(401, requestID: "req-1")) { _ = try await client.delta(since: clock.now) }
        #expect(transport.requests.filter { $0.method == .POST }.count == 2)
    }

    @Test(arguments: [408, 429])
    func `Throttling answers are their own error`(_ status: Int) async throws {
        let client = try NMSTest.client(transport, clock: clock)
        transport.queryStatus = status
        await #expect(throws: NMSError.rateLimited(status: status, requestID: "req-1")) {
            _ = try await client.delta(since: clock.now)
        }
    }

    @Test func `A full load fetches the content path at once, without the format header, and errors hide tokens`() async throws {
        let client = try NMSTest.client(transport, clock: clock)
        transport.full = Data([1, 2, 3])
        #expect(try await client.fullLoad() == Data([1, 2, 3]))
        let gets = transport.requests.filter { $0.method == .GET }
        #expect(gets.count == 2)
        #expect(gets[0].url.hasSuffix("/notams?classification=INTERNATIONAL&allowRedirect=false"))
        #expect(gets[1].url == "https://api.example.test/nmsapi/v1/content/RklYVFVSRS1OT1QtQS1SRUFMLVBBVEg")
        #expect(!gets[1].headers.contains { $0.0 == "nmsResponseFormat" })
        let description = NMSError.rateLimited(status: 429, requestID: "req-1").description
        #expect(!description.contains("tok-") && !description.contains("content"))
    }

    @Test(arguments: [("/content/abc", "https://api.example.test/nmsapi/v1/content/abc"),
                      ("/nmsapi/v1/content/abc", "https://api.example.test/nmsapi/v1/content/abc")])
    func `Content paths join the API base in both forms`(_ path: String, _ url: String) throws {
        #expect(try NMSTest.client(transport, clock: clock).contentURL(path) == url)
    }
}

struct NotamFeedModeTests {
    let now = NMSTest.time

    @Test func `A fresh instance starts with a full load`() {
        #expect(NotamFeed.mode(NotamState(), now: now) == .full)
    }

    @Test func `No pull within 180 seconds of the previous one`() {
        let s = NotamState(watermark: now - 100, lastPullAt: now - 179, lastFullPullAt: now - 3600)
        guard case .skip = NotamFeed.mode(s, now: now) else { Issue.record("expected a skip"); return }
    }

    @Test func `Within 24 hours of a full pull, a delta from the watermark minus 60 seconds`() {
        let s = NotamState(watermark: now - 210, lastPullAt: now - 210, lastFullPullAt: now - 23 * 3600)
        #expect(NotamFeed.mode(s, now: now) == .delta(since: now - 270))
        let old = NotamState(watermark: now - 30 * 3600, lastPullAt: now - 210, lastFullPullAt: now - 3600)
        #expect(NotamFeed.mode(old, now: now) == .delta(since: now - NotamFeed.maxDeltaBack))
        let due = NotamState(watermark: now - 210, lastPullAt: now - 210, lastFullPullAt: now - 24 * 3600)
        #expect(NotamFeed.mode(due, now: now) == .full)
    }

    @Test func `The cursor round-trips and refuses junk`() {
        let c = NotamCursor(seq: 42, locations: ["NWWW", "NFFN"], firs: ["NFFF"])
        #expect(NotamCursor(c.text) == c)
        #expect(!c.text.contains("=") && !c.text.contains("+") && !c.text.contains("/"))
        for junk in ["", "abc", NotamCursor(seq: 1, locations: [], firs: []).text + "x", Data("2.1..".utf8).base64EncodedString()] {
            #expect(NotamCursor(junk) == nil)
        }
    }

    @Test func `The gzip build time is read from the header`() {
        var gz = TestGzip.compress(Data("x".utf8))
        #expect(Gunzip.modificationTime(gz) == nil)
        gz.replaceSubrange(4 ..< 8, with: [0x10, 0x32, 0x0E, 0x6B])
        #expect(Gunzip.modificationTime(gz) == Date(timeIntervalSince1970: 0x6B0E_3210))
    }
}

extension DatabaseTests {
    @Suite struct NotamTests {
        let transport = StubTransport()
        let clock = TestClock(NMSTest.time)

        var dependencies: Dependencies {
            var d = Dependencies()
            d.transport = transport
            d.upstream = StubUpstream()
            d.now = clock.function
            d.deviceRequestsPerMinute = 1000
            return d
        }

        func run(_ app: Application) async -> Int {
            await FeedRunner(feed: NotamFeed(), database: app.db, services: app.hub, logger: Logger(label: "test"))
                .runOnce()
        }

        func active(_ app: Application, _ designator: String, at location: String) async throws -> Int {
            let d = try #require(NotamDesignator(designator))
            return try await TestDatabase.count(app, """
                SELECT COUNT(*) AS n FROM product p JOIN notam n ON n.product_id = p.id
                WHERE p.status = 'active' AND n.series = \(bind: d.series) AND n.number = \(bind: d.number)
                  AND n.year = \(bind: d.year) AND n.location = \(bind: location)
                """)
        }

        func runs(_ app: Application) async throws -> [(feed: String, status: String)] {
            let sql = app.db as! any SQLDatabase
            return try await sql.raw("SELECT feed, status FROM ingestion_run ORDER BY id").all().map {
                (try $0.decode(column: "feed", as: String.self), try $0.decode(column: "status", as: String.self))
            }
        }

        /// A fresh database with the full-load fixture applied by the feed.
        func prepare(_ app: Application) async throws {
            try await TestDatabase.reset(app)
            transport.full = try NMSTest.fullFixtureGz()
            #expect(await run(app) == 0)
        }

        @Test func `The first run is a full load, the next ones deltas, and the guards hold`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let held = try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM notam")
                // Every recorded feature in effect at the test time, and nothing else.
                #expect(held == (try NMSTest.inEffectCount()))
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM product_payload") == held)
                #expect(try await runs(app).map(\.feed) == ["notam-full"])

                clock.advance(60)
                #expect(await run(app) == 0)  // skipped: too soon
                #expect(transport.requests.filter { $0.method == .GET }.count == 2)

                clock.advance(150)
                transport.delta = try Fixture.data("nms/delta.json")
                #expect(await run(app) == 0)
                #expect(try await runs(app).map(\.feed) == ["notam-full", "notam", "notam-delta"])
                let since = try #require(transport.requests.last?.url.components(separatedBy: "lastUpdatedDate=").last)
                // The watermark of a full load is the file's build time (unknown here: 15 minutes before the pull).
                #expect(since == ISOTime.format(NMSTest.time - 15 * 60 - 60))

                // The recorded delta: the NOTAMR pair at two locations is held, the NOTAMs it ends are not stored.
                #expect(try await active(app, "A0102/26", at: "UKBV") == 1)
                #expect(try await active(app, "A0102/26", at: "UKDV") == 1)
                #expect(try await active(app, "A0099/26", at: "UKBV") == 0)
                #expect(try await active(app, "N1444/26", at: "URRV") == 1)
                #expect(try await active(app, "N1333/26", at: "URRV") == 0)

                // A failed delta does not move the watermark.
                let state = try await NotamState.peek(app.db as! any SQLDatabase)
                clock.advance(210)
                transport.queryStatus = 500
                #expect(await run(app) == 1)
                #expect(try await NotamState.peek(app.db as! any SQLDatabase).watermark == state.watermark)
                #expect(try await runs(app).last?.status == "failed")
            }
        }

        @Test func `A NOTAMR supersedes and a NOTAMC cancels only at the same location`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                #expect(try await active(app, "A1437/22", at: "NWWW") == 1)
                // The same number at another location must survive.
                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000001", text: "A1437/22 NOTAMN\nQ) KZNY/QXXXX/IV/NBO/E/000/999/\nA) KZNY B) 2212231008 C) PERM\nE) OTHER STATE", location: "KZNY"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000002", text: "A2000/26 NOTAMR A1437/22\nQ) NFFF/QMTXX/IV/NBO/A/000/999/2201S16613E005\nA) NWWW B) 2612010850 C) PERM\nE) NEW TEXT", location: "NWWW"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A1437/22", at: "NWWW") == 0)
                #expect(try await active(app, "A1437/22", at: "KZNY") == 1)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM product old JOIN product new ON new.id = old.superseded_by
                    JOIN notam n ON n.product_id = new.id
                    WHERE old.status = 'superseded' AND n.number = 2000 AND n.ref_product_id = old.id
                    """) == 1)

                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000003", text: "A2001/26 NOTAMC A2000/26\nQ) NFFF/QMTXX/IV/NBO/A/000/999/\nA) NWWW B) 2612010855\nE) CNL", location: "NWWW", end: "2026-12-04T08:55:00Z"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A2000/26", at: "NWWW") == 0)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM notam WHERE number = 2000 AND cancelled_at IS NOT NULL
                    """) == 1)
            }
        }

        @Test func `Ingesting the same records twice allocates no change number`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let records = try NMSGeoJSON.parseFullLoad(try Fixture.data("nms/full-load.json")).records
                let seq = try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state")
                let ingest = NotamIngest(writer: ProductWriter(database: app.db, now: clock.function), runID: nil,
                                         now: clock.function)
                let stats = try await ingest.apply(records, fetchedAt: clock.now)
                #expect(stats.new == 0 && stats.changed == 0 && stats.ended == 0)
                #expect(try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state") == seq)
            }
        }

        @Test func `The next day's unchanged full load bumps no change number and gives subscribers no event`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let sql = app.db as! any SQLDatabase
                let locations = try await sql.raw("""
                    SELECT DISTINCT location_icao FROM product WHERE kind = 'notam' AND status = 'active'
                    ORDER BY location_icao LIMIT 300
                    """).all().map { try $0.decode(column: "location_icao", as: String.self) }
                #expect(locations.count > 10)
                _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                           allowDevelopment: false, on: app.db, now: clock.now)
                let token = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                         now: clock.now).token
                let put = try await DatabaseTests.SubscriptionTests.send(
                    app, .PUT, "v1/subscriptions/full-load", token: token,
                    body: SubscriptionRequest(airports: locations, validUntil: clock.now + 48 * 3600, products: ["notam"]))
                let sub = try WireJSON.decoder().decode(SubscriptionResponse.self, from: Data(buffer: put.body))
                let before = try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state")

                clock.advance(24 * 3600 + 1)
                transport.full = try NMSTest.fullFixtureGz()
                #expect(await run(app) == 0)
                #expect(try await runs(app).last?.feed == "notam-full")
                // Only expiries (NOTAMs whose end passed during the day) may take a change number.
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM product WHERE kind = 'notam' AND change_seq > \(unsafeRaw: String(before))
                      AND status <> 'expired'
                    """) == 0)
                #expect(try await TestDatabase.count(app, """
                    SELECT items_new + items_changed AS n FROM ingestion_run ORDER BY id DESC LIMIT 1
                    """) == 0)
                let changes = try await DatabaseTests.SubscriptionTests.send(
                    app, .GET, "v1/changes?subscription=\(sub.subscriptionID)&after=0", token: token)
                #expect(changes.status == .ok)
                #expect(try WireJSON.decoder().decode(ChangesResponse.self, from: Data(buffer: changes.body)).events.isEmpty)
            }
        }

        @Test func `A full load ends what it no longer holds, except what changed after the file was built`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let sql = app.db as! any SQLDatabase
                let ids = try await sql.raw("""
                    SELECT n.upstream_id FROM notam n JOIN product p ON p.id = n.product_id
                    WHERE p.location_icao = 'NFFN' AND p.status = 'active' ORDER BY n.upstream_id LIMIT 2
                    """).all().map { try $0.decode(column: "upstream_id", as: String.self) }
                #expect(ids.count == 2)
                // The second one was updated after the next file was built.
                try await sql.raw("""
                    UPDATE notam SET upstream_updated = \(bind: clock.now + 86_400) WHERE upstream_id = \(bind: ids[1])
                    """).run()
                clock.advance(24 * 3600 + 1)
                transport.full = try NMSTest.fullFixtureGz(dropping: Set(ids))
                #expect(await run(app) == 0)
                #expect(try await runs(app).last?.feed == "notam-full")
                let statuses = try await sql.raw("""
                    SELECT n.upstream_id, p.status FROM notam n JOIN product p ON p.id = n.product_id
                    WHERE n.upstream_id IN (\(binds: ids)) ORDER BY n.upstream_id
                    """).all().map { try $0.decode(column: "status", as: String.self) }
                #expect(statuses == ["cancelled", "active"])
            }
        }

        @Test func `Import records the pull, so the feed continues with deltas`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let result = try await NotamImport.run(try NMSTest.fullFixtureGz(), pulledAt: clock.now - 600, app: app)
                #expect(result.stats.new == (try NMSTest.inEffectCount()))
                let state = try await NotamState.peek(app.db as! any SQLDatabase)
                #expect(state.lastFullPullAt == clock.now - 600 && state.lastFullFileAt != nil)
                #expect(await run(app) == 0)
                #expect(try await runs(app).map(\.feed) == ["notam-full", "notam-delta"])
                #expect(!transport.requests.contains { $0.url.contains("allowRedirect") })
            }
        }

        @Test func `Ended NOTAMs are purged after 7 days and old cursors answer 410`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let token = try await token(app)
                let first = try await get(app, "v1/notams?locations=NWWW", token: token)
                let cursor = try decode(first).cursor
                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000002", text: "A2000/26 NOTAMR A1437/22\nQ) NFFF/QMTXX/IV/NBO/A/000/999/\nA) NWWW B) 2612010850 C) PERM\nE) NEW", location: "NWWW"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))
                clock.advance(8 * 86_400)
                let purged = try await housekeeping.purge()
                #expect(purged.notam >= 1)
                let gone = try await get(app, "v1/notams?locations=NWWW&cursor=\(cursor)", token: token)
                #expect(gone.status == .gone)
            }
        }

        /// An EST NOTAM whose estimated end is already past (08:00 on the test day, the clock is at 09:00).
        static var estimated: [String: Any] { NMSTest.feature(
            id: "NMS_ID_9000000000000010",
            text: "A2100/26 NOTAMN\nQ) NFFF/QMRLC/IV/NBO/A/000/999/2201S16613E005\nA) NWWW B) 2611300800 C) 2612010800 EST\nE) RWY 11/29 CLSD",
            location: "NWWW", issued: "2026-11-30T07:00:00Z", end: "2026-12-01T08:00:00Z") }

        @Test func `An EST NOTAM past its estimated end stays in force until a NOTAMC or a full load ends it`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let token = try await token(app)
                transport.delta = try NMSTest.deltaBody([Self.estimated])
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A2100/26", at: "NWWW") == 1)

                // Expiry and purge leave it alone; it is still served, with its end and the estimated flag.
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))
                try await housekeeping.expire()
                try await housekeeping.purge()
                #expect(try await active(app, "A2100/26", at: "NWWW") == 1)
                let body = try decode(try await get(app, "v1/notams?locations=NWWW", token: token))
                let est = try #require(body.notams.first { $0.designator == "A2100/26" })
                #expect(est.isEstimatedEnd && est.validTo == ISOTime.parse("2026-12-01T08:00:00Z"))
                let rows = try await WatchList.list(on: app.db, now: clock.now)
                #expect(rows.isEmpty)
                #expect(try await NotamQuery.count(.init(locations: ["NWWW"], firs: []), on: app.db as! any SQLDatabase,
                                                    now: clock.now) >= body.notams.count)

                // Expired by the former rule: the provider still holding it brings it back.
                let sql = app.db as! any SQLDatabase
                try await sql.raw("""
                    UPDATE product p JOIN notam n ON n.product_id = p.id SET p.status = 'expired', p.ended_at = \(bind: clock.now)
                    WHERE n.number = 2100
                    """).run()
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A2100/26", at: "NWWW") == 1)
                let delta = try decode(try await get(app, "v1/notams?locations=NWWW&cursor=\(body.cursor)", token: token))
                #expect(delta.notams.map(\.designator) == ["A2100/26"] && delta.removed.isEmpty)

                // A NOTAMC ends it.
                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000011", text: "A2101/26 NOTAMC A2100/26\nQ) NFFF/QMRLC/IV/NBO/A/000/999/\nA) NWWW B) 2612010905\nE) RWY 11/29 OPEN", location: "NWWW", issued: "2026-12-01T09:05:00Z", end: "2026-12-04T09:05:00Z"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A2100/26", at: "NWWW") == 0)
            }
        }

        @Test func `A full load that no longer holds an EST NOTAM ends it`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                transport.delta = try NMSTest.deltaBody([Self.estimated])
                clock.advance(210)
                #expect(await run(app) == 0)
                #expect(try await active(app, "A2100/26", at: "NWWW") == 1)
                clock.advance(24 * 3600)
                transport.full = try NMSTest.fullFixtureGz()
                #expect(await run(app) == 0)
                #expect(try await runs(app).last?.feed == "notam-full")
                #expect(try await active(app, "A2100/26", at: "NWWW") == 0)
            }
        }

        // MARK: /v1/notams

        func token(_ app: Application) async throws -> String {
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                       allowDevelopment: false, on: app.db, now: clock.now)
            return try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                now: clock.now).token
        }

        func get(_ app: Application, _ path: String, token: String) async throws -> TestingHTTPResponse {
            try await ReadAPITests.get(app, path, token: token)
        }

        func decode(_ res: TestingHTTPResponse) throws -> NotamsResponse {
            try WireJSON.decoder().decode(NotamsResponse.self, from: Data(buffer: res.body))
        }

        @Test func `A full answer, then deltas by cursor, with removals and list changes`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let token = try await token(app)
                let res = try await get(app, "v1/notams?locations=NWWW,nffn,NZAA", token: token)
                #expect(res.status == .ok)
                let full = try decode(res)
                #expect(full.fullReload && full.removed.isEmpty)
                #expect(Set(full.notams.map(\.location)) == ["NWWW", "NFFN", "NZAA"])
                #expect(full.notams.allSatisfy { $0.action != "cancel" && $0.source.provider == "faa-nms" })
                #expect(full.coverage == ["NWWW": .complete, "NFFN": .complete, "NZAA": .complete])
                let perm = try #require(full.notams.first { $0.designator == "A1437/22" })
                #expect(perm.isPermanent && perm.validTo == nil && perm.fir == "NFFF" && perm.qCode == "QMTXX")
                // The contract's keys are always there, null included.
                let json = try #require(try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any])
                let first = try #require((json["notams"] as? [[String: Any]])?.first)
                #expect(Set(["id", "location", "action", "references", "qCode", "validFrom", "validTo", "isPermanent",
                             "isEstimatedEnd", "schedule", "publishedAt", "raw", "source"]).isSubset(of: Set(first.keys)))

                // Nothing changed: an empty delta.
                let same = try decode(try await get(app, "v1/notams?locations=NWWW,NFFN,NZAA&cursor=\(full.cursor)", token: token))
                #expect(!same.fullReload && same.notams.isEmpty && same.removed.isEmpty)

                transport.delta = try NMSTest.deltaBody([
                    NMSTest.feature(id: "NMS_ID_9000000000000002", text: "A2000/26 NOTAMR A1437/22\nQ) NFFF/QMTXX/IV/NBO/A/000/999/\nA) NWWW B) 2612010850 C) PERM\nE) NEW", location: "NWWW"),
                ])
                clock.advance(210)
                #expect(await run(app) == 0)
                // A shrunk list still gets a delta.
                let delta = try decode(try await get(app, "v1/notams?locations=NWWW,NFFN&cursor=\(full.cursor)", token: token))
                #expect(!delta.fullReload)
                #expect(delta.notams.map(\.designator) == ["A2000/26"])
                #expect(delta.notams.first?.action == "replace")
                #expect(delta.notams.first?.references == NotamID(series: "A", number: 1437, year: 2022))
                #expect(delta.removed == [NotamRemoval(id: NotamID(series: "A", number: 1437, year: 2022), location: "NWWW")])
                // A grown list gets everything again.
                let grown = try decode(try await get(app, "v1/notams?locations=NWWW,YSSY&cursor=\(full.cursor)", token: token))
                #expect(grown.fullReload && grown.notams.contains { $0.location == "YSSY" })
            }
        }

        @Test func `FIRs match item A or an en-route Q-line FIR`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                let token = try await token(app)
                let body = try decode(try await get(app, "v1/notams?firs=NFFF", token: token))
                #expect(body.notams.contains { $0.location == "NFFF" })
                #expect(body.notams.contains { $0.location != "NFFF" && $0.fir == "NFFF" })
                #expect(body.notams.allSatisfy { $0.location == "NFFF" || ($0.q?.scope ?? "").contains(where: { "EW".contains($0) }) })
                #expect(!body.notams.contains { $0.location == "NWWW" && $0.q?.scope == "A" })
                #expect(body.coverage == ["NFFF": .complete])
            }
        }

        @Test(arguments: [("", "locations or firs"), ("locations=NW!W", "invalid locations"),
                          ("locations=NWWW&cursor=abc", "cursor")])
        func `Malformed NOTAM queries answer 400`(_ query: String, _ message: String) async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let res = try await get(app, "v1/notams?\(query)", token: try await token(app))
                #expect(res.status == .badRequest)
                let body = try WireJSON.decoder().decode(ErrorBody.self, from: Data(buffer: res.body))
                #expect(body.error.message.contains(message))
            }
        }

        @Test func `Coverage is partial before the first full load and failed when the feed fails`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let sql = app.db as! any SQLDatabase
                try await sql.raw("""
                    INSERT INTO feed_state (source_id, feed, last_ok_at, detail)
                    VALUES (3, 'notam', \(bind: clock.now), '{"lastFullPullAt":"2026-12-01T08:00:00Z"}')
                    """).run()
                let token = try await token(app)
                #expect(try decode(try await get(app, "v1/notams?locations=NWWW", token: token)).coverage == ["NWWW": .partial])
                try await sql.raw("UPDATE feed_state SET consecutive_failures = 3 WHERE feed = 'notam'").run()
                #expect(try decode(try await get(app, "v1/notams?locations=NWWW", token: token)).coverage == ["NWWW": .failed])
            }
        }

        @Test func `The watch list adds, lists with counts, and removes`() async throws {
            try await withTestApp(config: try NMSTest.config(), dependencies: dependencies) { app in
                try await prepare(app)
                try await WatchList.add("nwww", fir: false, note: "Noumea", on: app.db, now: clock.now)
                try await WatchList.add("NFFF", fir: true, note: nil, on: app.db, now: clock.now)
                #expect(throws: CommandFailure.self) { try WatchList.entry("NW!W", fir: false) }
                let rows = try await WatchList.list(on: app.db, now: clock.now)
                #expect(rows.map(\.kind) == ["aerodrome", "fir"])
                let nwww = try #require(rows.first { $0.icao == "NWWW" })
                #expect(nwww.kind == "aerodrome" && nwww.note == "Noumea" && nwww.activeNotams >= 15)
                #expect(try await WatchList.remove(.init(kind: "fir", icao: "NFFF"), on: app.db))
                #expect(try await !WatchList.remove(.init(kind: "fir", icao: "NFFF"), on: app.db))
            }
        }
    }
}
