import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor

@testable import blinkhub

extension DatabaseTests {
    @Suite struct FeedTests {
        let upstream = StubUpstream()
        let clock = TestClock()

        var dependencies: Dependencies {
            var d = Dependencies()
            d.upstream = upstream
            d.now = clock.function
            return d
        }

        static func run(_ feed: any Feed, _ app: Application) async -> Int {
            await FeedRunner(feed: feed, database: app.db, services: app.hub, logger: Logger(label: "test")).runOnce()
        }

        static func statuses(_ app: Application) async throws -> [String] {
            let sql = app.db as! any SQLDatabase
            return try await sql.raw("SELECT status FROM ingestion_run ORDER BY id").all()
                .map { try $0.decode(column: "status", as: String.self) }
        }

        /// A METAR file with the fixture's header and the given (raw, station, time) rows.
        static func metarCSV(_ rows: [(String, String, String)]) throws -> Data {
            let header = String(decoding: try Fixture.data("awc/metars.cache.csv"), as: UTF8.self)
                .split(separator: "\n")[0]
            let width = header.split(separator: ",", omittingEmptySubsequences: false).count
            let lines = rows.map { raw, station, time in
                (["\"\(raw)\"", station, time] + Array(repeating: "", count: width - 3)).joined(separator: ",")
            }
            return Data(([String(header)] + lines).joined(separator: "\n").utf8)
        }

        static func tafXML(_ tafs: [(raw: String, station: String, issued: String, from: String, to: String)]) -> Data {
            let body = tafs.map {
                "<TAF><raw_text>\($0.raw)</raw_text><station_id>\($0.station)</station_id><issue_time>\($0.issued)</issue_time><valid_time_from>\($0.from)</valid_time_from><valid_time_to>\($0.to)</valid_time_to></TAF>"
            }.joined()
            return Data("<?xml version=\"1.0\"?><response><data num_results=\"\(tafs.count)\">\(body)</data></response>".utf8)
        }

        @Test func `Ingesting the METAR fixture twice creates rows once`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.serve("metars.cache.csv.gz", try Fixture.data("awc/metars.cache.csv.gz"))
                let parsed = try AWCMetarCSV.parse(try Fixture.data("awc/metars.cache.csv")).records
                let keys = Set(parsed.map { MetarFeed.input($0, fetchedAt: clock.now).naturalKey })
                let stations = Set(parsed.map(\.station))

                #expect(await Self.run(MetarFeed(), app) == 0)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM product WHERE kind = 'metar'")
                    == keys.count)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM metar") == keys.count)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM product WHERE kind = 'metar' AND status = 'active'
                    """) == stations.count)
                let seq = try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state")

                #expect(await Self.run(MetarFeed(), app) == 0)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM product WHERE kind = 'metar'")
                    == keys.count)
                #expect(try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state") == seq)
                #expect(try await Self.statuses(app) == ["ok", "ok"])
            }
        }

        @Test func `A changed METAR gets a new change number and a newer one supersedes it`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let t0 = "2026-12-01T07:00:00.000Z", t1 = "2026-12-01T07:30:00.000Z"
                upstream.serve("metars.cache.csv.gz", TestGzip.compress(try Self.metarCSV([
                    ("NWWW 010700Z 12010KT 9999 FEW020 27/20 Q1012", "NWWW", t0)])))
                #expect(await Self.run(MetarFeed(), app) == 0)
                let sql = app.db as! any SQLDatabase
                let first = try #require(try await sql.raw("SELECT id, change_seq FROM product").all().first)
                let id = try first.decode(column: "id", as: UInt64.self)
                #expect(try first.decode(column: "change_seq", as: UInt64.self) == 1)

                // Same station and time, corrected text upstream: the same row, a new change number.
                upstream.serve("metars.cache.csv.gz", TestGzip.compress(try Self.metarCSV([
                    ("NWWW 010700Z 12012KT 9999 FEW020 27/20 Q1012", "NWWW", t0)])))
                #expect(await Self.run(MetarFeed(), app) == 0)
                let changed = try #require(try await ProductModel.find(id, on: app.db))
                #expect(changed.changeSeq == 2)
                #expect(changed.raw.contains("12012KT"))

                // A newer observation: a new row; the previous one is superseded by it.
                upstream.serve("metars.cache.csv.gz", TestGzip.compress(try Self.metarCSV([
                    ("NWWW 010730Z 13010KT 9999 FEW020 27/20 Q1012", "NWWW", t1)])))
                #expect(await Self.run(MetarFeed(), app) == 0)
                let old = try #require(try await ProductModel.find(id, on: app.db))
                #expect(old.status == "superseded")
                #expect(old.changeSeq == 4)
                let newest = try #require(try await ProductModel.query(on: app.db).filter(\.$status == "active").first())
                #expect(old.supersededBy == newest.id)
                #expect(newest.changeSeq == 3)
            }
        }

        @Test func `TAFs ingest, and a new issue supersedes the previous one`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.serve("tafs.cache.xml.gz", try Fixture.data("awc/tafs.cache.xml.gz"))
                #expect(await Self.run(TafFeed(), app) == 0)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM taf") == 64)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM taf WHERE is_amended = 1") > 0)

                upstream.serve("tafs.cache.xml.gz", TestGzip.compress(Self.tafXML([
                    ("TAF AMD NWWW 010900Z 0109/0209 12012KT 9999 FEW020", "NWWW", "2026-12-01T09:00:00Z",
                     "2026-12-01T09:00:00Z", "2026-12-02T09:00:00Z")])))
                #expect(await Self.run(TafFeed(), app) == 0)
                let nwww = try await TafModel.query(on: app.db).filter(\.$station == "NWWW").sort(\.$issuedAt).all()
                #expect(nwww.count == 2)
                let statuses = try await ProductModel.query(on: app.db).filter(\.$locationICAO == "NWWW")
                    .filter(\.$kind == "taf").sort(\.$issuedAt).all().map(\.status)
                #expect(statuses == ["superseded", "active"])
                #expect(nwww.last?.isAmended == true)
            }
        }

        @Test func `SIGMETs ingest with geometry and a CNL bulletin cancels its series`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.serve("sigmets.cache.json.gz", try Fixture.data("awc/sigmets.cache.json.gz"))
                #expect(await Self.run(SigmetFeed(), app) == 0)
                let areas = try AWCSigmetJSON.parse(try Fixture.data("awc/sigmets.cache.json")).records
                    .flatMap(AWCSigmetJSON.areas(of:))
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM sigmet") == areas.count)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM product WHERE kind = 'sigmet' AND geometry IS NOT NULL
                    """) == areas.count)

                // Ingested again with the edge cases: the CNL bulletin for NFFF series 03 arrives.
                upstream.serve("sigmets.cache.json.gz", try Fixture.data("awc/sigmets-edge.json.gz"))
                clock.advance(15 * 60)
                #expect(await Self.run(SigmetFeed(), app) == 0)
                let nadi = try await SigmetModel.query(on: app.db).filter(\.$fir == "NFFF").filter(\.$series == "03")
                    .all()
                #expect(nadi.count == 2)
                #expect(nadi.allSatisfy { $0.cancelledAt != nil })
                for area in nadi {
                    let product = try #require(try await ProductModel.find(area.id, on: app.db))
                    #expect(product.status == "cancelled")
                }
                let cancel = try #require(try await SigmetModel.query(on: app.db).filter(\.$cancelsSeries == "03")
                    .first())
                #expect(cancel.wireID == "NFFF-04-1796110200-a")
                let wrap = try #require(try await SigmetModel.query(on: app.db).filter(\.$fir == "NZZO")
                    .filter(\.$series == "21").first())
                let wrapProduct = try #require(try await ProductModel.find(wrap.id, on: app.db))
                #expect(wrapProduct.bboxWraps)
                #expect(wrap.baseFL == 300 && wrap.topFL == 400)
                // SIGMETs no longer in the file are kept until their end of validity.
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM product WHERE kind = 'sigmet' AND status = 'active'
                    """) > 3)
            }
        }

        @Test func `An unchanged file answers not-modified through its stored validators`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.serve("stations.cache.json.gz", try Fixture.data("awc/stations.cache.json.gz"),
                               etag: "\"st-1\"")
                #expect(await Self.run(StationsFeed(), app) == 0)
                #expect(await Self.run(StationsFeed(), app) == 0)
                #expect(try await Self.statuses(app) == ["ok", "not-modified"])
                #expect(upstream.requests.last?.validators.etag == "\"st-1\"")
                let stations = try AWCStationsJSON.parse(try Fixture.data("awc/stations.cache.json")).records
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM location WHERE kind = 'station'")
                    == Set(stations.map(\.icao)).count)
            }
        }

        @Test func `An upstream failure is recorded and counted`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                upstream.failure = UpstreamError.status(503)
                #expect(await Self.run(MetarFeed(), app) == 1)
                #expect(await Self.run(MetarFeed(), app) == 2)
                let sql = app.db as! any SQLDatabase
                let row = try #require(try await sql.raw("SELECT http_status, error FROM ingestion_run").all().first)
                #expect(try row.decode(column: "http_status", as: Int?.self) == 503)
                #expect(try await Self.statuses(app) == ["failed", "failed"])
            }
        }
    }
}
