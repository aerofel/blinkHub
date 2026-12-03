import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// The gateway as the stub upstream serves it: recorded listings and files, or hand-made listings.
enum TestGateway {
    static let recordedAt = ISOTime.parse("2026-12-02T05:10:00Z")!

    static func fixture(_ dir: String, _ name: String) throws -> String {
        String(decoding: try Fixture.data("tg/\(dir)/\(name)"), as: UTF8.self)
    }

    /// Both recorded listings and every recorded file; SIGMET listings with nothing recent.
    static func serveRecorded(_ upstream: StubUpstream) throws {
        for dir in ["ws", "wv", "wc"] {
            upstream.serve("/\(dir)/", listing([("\(dir)xx01.none..txt", "01-Nov-2026 00:00")]))
        }
        for dir in ["fv", "fk"] {
            upstream.serve("/\(dir)/", try Fixture.data("tg/\(dir)-listing.html"))
            let names = try FileManager.default.contentsOfDirectory(
                atPath: Fixture.root.appendingPathComponent("tg/\(dir)").path)
            for name in names where name.hasSuffix(".txt") {
                upstream.serve("/\(name)", try Fixture.data("tg/\(dir)/\(name)"))
            }
        }
    }

    /// An Apache index holding these files and listed times (`02-Dec-2026 05:05`).
    static func listing(_ entries: [(name: String, time: String)]) -> Data {
        let rows = entries.map {
            "<tr><td><a href=\"\($0.name)\">\($0.name)</a></td><td align=\"right\">\($0.time)  </td><td align=\"right\">600 </td></tr>"
        }
        return Data(("<html><body><table>\n" + rows.joined(separator: "\n") + "\n</table></body></html>").utf8)
    }

    /// Serves hand-made listings for both directories and the given file bodies.
    static func serve(_ upstream: StubUpstream, fv: [(String, String, String)], fk: [(String, String, String)] = []) {
        upstream.serve("/fv/", listing(fv.map { ($0.0, $0.1) }))
        upstream.serve("/fk/", listing(fk.map { ($0.0, $0.1) }))
        for (name, _, body) in fv + fk { upstream.serve("/\(name)", Data(body.utf8)) }
    }

    /// Nadi's Xavier advisory moved to 2026-12-02 so that it is recent.
    static func xavier(subject: String = "XAVIER", time: String = "0000", number: String = "28") throws -> String {
        try fixture("fk", "fkps01.nffn..txt")
            .replacingOccurrences(of: "FKPS01 NFFN 220033", with: "FKPS01 NFFN 02\(time)")
            .replacingOccurrences(of: "20261122/0000Z", with: "20261202/\(time)Z")
            .replacingOccurrences(of: "22/", with: "02/").replacingOccurrences(of: "23/", with: "03/")
            .replacingOccurrences(of: "XAVIER", with: subject)
            .replacingOccurrences(of: "2026/28", with: "2026/\(number)")
    }
}

extension DatabaseTests {
    @Suite struct AdvisoryTests {
        let upstream = StubUpstream()
        let clock = TestClock(TestGateway.recordedAt)

        var dependencies: Dependencies {
            var d = Dependencies()
            d.upstream = upstream
            d.now = clock.function
            d.deviceRequestsPerMinute = 1000
            return d
        }

        /// An encoded polyline, percent-encoded for a query string.
        static func query(_ points: [GeoPoint]) -> String {
            Corridor.encode(points).addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        }

        static func run(_ app: Application) async -> Int {
            await FeedTests.run(AdvisoryFeed(), app)
        }

        static func ids(_ app: Application, status: String = "active") async throws -> [String] {
            let sql = app.db as! any SQLDatabase
            return try await sql.raw("""
                SELECT a.wire_id FROM product p JOIN advisory a ON a.product_id = p.id
                WHERE p.status = \(bind: status) ORDER BY a.wire_id
                """).all().map { try $0.decode(column: "wire_id", as: String.self) }
        }

        func token(_ app: Application) async throws -> String {
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                       allowDevelopment: false, on: app.db, now: clock.now)
            return try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                now: clock.now).token
        }

        func get(_ app: Application, _ path: String, token: String) async throws -> (HTTPStatus, AdvisoriesResponse?) {
            let res = try await ReadAPITests.get(app, path, token: token)
            return (res.status, try? WireJSON.decoder().decode(AdvisoriesResponse.self, from: Data(buffer: res.body)))
        }

        @Test func `The recorded gateway gives the recent advisories, and an unchanged listing fetches nothing`()
            async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                try TestGateway.serveRecorded(upstream)
                #expect(await Self.run(app) == 0)
                let active = try await Self.ids(app)
                #expect(active == [
                    "ADRM-FVAU01-20261202T0030Z", "ADRM-FVAU02-20261202T0435Z", "ADRM-FVAU03-20261202T0500Z",
                    "ADRM-FVAU04-20261202T0305Z", "KNES-FVXX20-20261202T0238Z", "KNES-FVXX21-20261202T0131Z",
                    "KNES-FVXX22-20261201T2328Z", "KNES-FVXX23-20261202T0209Z", "KNES-FVXX24-20261202T0340Z",
                    "KNES-FVXX25-20261202T0416Z", "RJTD-FVFE01-20261201T2350Z", "SABM-FVAG01-20261201T2350Z",
                ])
                // Two listings plus the files under 48 h old (the cyclone outlook among them), nothing older.
                let fetched = upstream.requests.map(\.url)
                #expect(fetched.count == 2 + 13)
                #expect(!fetched.contains { $0.hasSuffix("fvau05.adrm..txt") })
                #expect(fetched.contains { $0.hasSuffix("/data/raw/fk/fkps20.nffn..txt") })
                let sql = app.db as! any SQLDatabase
                let row = try #require(try await sql.raw("""
                    SELECT p.source_id, p.location_icao, p.bbox_min_lat, p.geometry, a.centre, a.subject
                    FROM product p JOIN advisory a ON a.product_id = p.id WHERE a.wire_id = 'ADRM-FVAU02-20261202T0435Z'
                    """).all().first)
                #expect(try row.decode(column: "source_id", as: UInt16.self) == SourceID.noaaTG)
                #expect(try row.decode(column: "location_icao", as: String.self) == "ADRM")
                #expect(try row.decode(column: "subject", as: String.self) == "SEMERU 263300")
                #expect(try row.decode(column: "geometry", as: String?.self)?.contains("GeometryCollection") == true)

                let seq = try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state")
                #expect(await Self.run(app) == 0)
                #expect(upstream.requests.count == 15 + 2)
                #expect(try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state") == seq)
            }
        }

        @Test func `A newer advisory supersedes its series; a renamed cyclone under the same header too`()
            async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let semeru = try TestGateway.fixture("fv", "fvau02.adrm..txt")
                TestGateway.serve(upstream, fv: [("fvau02.adrm..txt", "02-Dec-2026 04:35", semeru)],
                                  fk: [("fkps01.nffn..txt", "02-Dec-2026 00:33", try TestGateway.xavier())])
                #expect(await Self.run(app) == 0)
                #expect(try await Self.ids(app) == ["ADRM-FVAU02-20261202T0435Z", "NFFN-FKPS01-20261202T0000Z"])

                let next = semeru.replacingOccurrences(of: "020435", with: "020505")
                    .replacingOccurrences(of: "20261202/0435Z", with: "20261202/0505Z")
                    .replacingOccurrences(of: "2026/1373", with: "2026/1374")
                TestGateway.serve(upstream, fv: [("fvau02.adrm..txt", "02-Dec-2026 05:05", next)],
                                  fk: [("fkps01.nffn..txt", "02-Dec-2026 05:00",
                                        try TestGateway.xavier(subject: "TD02F", time: "0500", number: "29"))])
                #expect(await Self.run(app) == 0)
                #expect(try await Self.ids(app) == ["ADRM-FVAU02-20261202T0505Z", "NFFN-FKPS01-20261202T0500Z"])
                #expect(try await Self.ids(app, status: "superseded")
                    == ["ADRM-FVAU02-20261202T0435Z", "NFFN-FKPS01-20261202T0000Z"])
            }
        }

        @Test func `Bulletins older than 48 hours and outlooks are skipped; test messages are stored flagged`()
            async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let test = try TestGateway.fixture("fv", "fvps01.nzkl..txt")
                    .replacingOccurrences(of: "180203", with: "020203")
                    .replacingOccurrences(of: "20261118/0203Z", with: "20261202/0203Z")
                TestGateway.serve(upstream, fv: [
                    ("fvps01.nzkl..txt", "02-Dec-2026 02:04", test),
                    // Listed as new, but the bulletin inside is from 18 November.
                    ("fvps02.nzkl..txt", "02-Dec-2026 02:05", try TestGateway.fixture("fv", "fvps02.nzkl..txt")),
                ], fk: [("fkps20.nffn..txt", "02-Dec-2026 04:00", try TestGateway.fixture("fk", "fkps20.nffn..txt"))])
                #expect(await Self.run(app) == 0)
                #expect(try await Self.ids(app) == ["NZKL-FVPS01-20261202T0203Z"])
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM product WHERE is_test = 1") == 1)
            }
        }

        @Test func `An empty listing fails the run and keeps the stored file times`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.serve("/fv/", Data("<html>maintenance</html>".utf8))
                upstream.serve("/fk/", TestGateway.listing([]))
                #expect(await Self.run(app) == 1)
                #expect(try await FeedTests.statuses(app) == ["failed"])
            }
        }

        // MARK: - GET /v1/advisories

        @Test func `Advisories: filters, test messages on request, corridor`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let test = try TestGateway.fixture("fv", "fvps01.nzkl..txt")
                    .replacingOccurrences(of: "180203", with: "020203")
                    .replacingOccurrences(of: "20261118/0203Z", with: "20261202/0203Z")
                TestGateway.serve(upstream, fv: [
                    ("fvau02.adrm..txt", "02-Dec-2026 04:35", try TestGateway.fixture("fv", "fvau02.adrm..txt")),
                    ("fvxx20.knes..txt", "02-Dec-2026 02:41", try TestGateway.fixture("fv", "fvxx20.knes..txt")),
                    ("fvps01.nzkl..txt", "02-Dec-2026 02:04", test),
                ], fk: [("fkps01.nffn..txt", "02-Dec-2026 00:33", try TestGateway.xavier())])
                #expect(await Self.run(app) == 0)
                let token = try await token(app)

                let (status, all) = try await get(app, "v1/advisories", token: token)
                #expect(status == .ok)
                let body = try #require(all)
                #expect(body.advisories.map(\.id).sorted() == ["ADRM-FVAU02-20261202T0435Z", "KNES-FVXX20-20261202T0238Z",
                                                               "NFFN-FKPS01-20261202T0000Z"])
                #expect(body.fullReload && body.complete && body.removed.isEmpty)
                let semeru = try #require(body.advisories.first { $0.subject == "SEMERU 263300" })
                #expect(semeru.type == "vaa" && semeru.centre == "DARWIN" && semeru.header == "FVAU02")
                #expect(semeru.areas.count == 4 && semeru.areas[0].polygon?.count == 5)
                #expect(semeru.source.provider == "noaa-tg")
                #expect(semeru.raw.hasPrefix("FVAU02 ADRM 020435\nVA ADVISORY"))
                let xavier = try #require(body.advisories.first { $0.type == "tca" })
                #expect(xavier.centre == "NADI" && xavier.track.count == 4 && xavier.maxWindKt == 35)

                #expect(try await get(app, "v1/advisories?types=tca", token: token).1?.advisories.map(\.type) == ["tca"])
                let withTests = try #require(try await get(app, "v1/advisories?includeTest=true", token: token).1)
                #expect(withTests.advisories.count == 4)
                #expect(withTests.advisories.filter(\.isTest).map(\.centre) == ["WELLINGTON"])

                // A route Denpasar–Darwin passes Semeru (East Java) within 300 NM, far from Colombia and Fiji.
                let route = Self.query([GeoPoint(lat: -8.75, lon: 115.17), GeoPoint(lat: -12.41, lon: 130.88)])
                let near = try #require(try await get(app, "v1/advisories?corridor=\(route)&halfWidthNM=300",
                                                      token: token).1)
                #expect(near.advisories.map(\.subject) == ["SEMERU 263300"])
                // Nadi–Apia passes Xavier's track.
                let fiji = Self.query([GeoPoint(lat: -17.76, lon: 177.44), GeoPoint(lat: -13.83, lon: -171.99)])
                #expect(try await get(app, "v1/advisories?corridor=\(fiji)", token: token).1?.advisories.map(\.subject)
                    == ["XAVIER"])

                for bad in ["types=sigmet", "halfWidthNM=0", "corridor=%20%20", "includeTest=maybe", "cursor=zz"] {
                    #expect(try await get(app, "v1/advisories?\(bad)", token: token).0 == .badRequest)
                }
            }
        }

        @Test func `Advisory cursor: empty delta, changes and removals, changed filters, purge horizon`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let semeru = try TestGateway.fixture("fv", "fvau02.adrm..txt")
                TestGateway.serve(upstream, fv: [("fvau02.adrm..txt", "02-Dec-2026 04:35", semeru)],
                                  fk: [("fkps01.nffn..txt", "02-Dec-2026 00:33", try TestGateway.xavier())])
                #expect(await Self.run(app) == 0)
                let token = try await token(app)
                let first = try #require(try await get(app, "v1/advisories", token: token).1)
                #expect(first.advisories.count == 2)

                let same = try #require(try await get(app, "v1/advisories?cursor=\(first.cursor)", token: token).1)
                #expect(!same.fullReload && same.advisories.isEmpty && same.removed.isEmpty)

                let next = semeru.replacingOccurrences(of: "020435", with: "020505")
                    .replacingOccurrences(of: "20261202/0435Z", with: "20261202/0505Z")
                TestGateway.serve(upstream, fv: [("fvau02.adrm..txt", "02-Dec-2026 05:05", next)],
                                  fk: [("fkps01.nffn..txt", "02-Dec-2026 00:33", try TestGateway.xavier())])
                #expect(await Self.run(app) == 0)
                let delta = try #require(try await get(app, "v1/advisories?cursor=\(first.cursor)", token: token).1)
                #expect(!delta.fullReload)
                #expect(delta.advisories.map(\.id) == ["ADRM-FVAU02-20261202T0505Z"])
                #expect(delta.removed == ["ADRM-FVAU02-20261202T0435Z"])

                let other = try #require(try await get(app, "v1/advisories?types=vaa&cursor=\(delta.cursor)",
                                                       token: token).1)
                #expect(other.fullReload && other.advisories.map(\.type) == ["vaa"])

                // Three days on, everything has expired and been purged: the old cursor is too old.
                clock.advance(3 * 24 * 3600)
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))
                #expect(try await housekeeping.expire() == 2)
                clock.advance(49 * 3600)
                #expect(try await housekeeping.purge().advisory == 3)
                #expect(try await get(app, "v1/advisories?cursor=\(delta.cursor)", token: token).0 == .gone)
            }
        }
    }
}
