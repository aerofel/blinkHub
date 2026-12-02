import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

extension DatabaseTests {
    @Suite struct ReadAPITests {
        let upstream = StubUpstream()
        let clock = TestClock()

        var dependencies: Dependencies {
            var d = Dependencies()
            d.upstream = upstream
            d.now = clock.function
            d.deviceRequestsPerMinute = 1000
            return d
        }

        /// Ingests the recorded fixtures and returns a device token.
        func prepare(_ app: Application) async throws -> String {
            try await TestDatabase.reset(app)
            upstream.serve("metars.cache.csv.gz", try Fixture.data("awc/metars.cache.csv.gz"))
            upstream.serve("tafs.cache.xml.gz", try Fixture.data("awc/tafs.cache.xml.gz"))
            upstream.serve("stations.cache.json.gz", try Fixture.data("awc/stations.cache.json.gz"))
            upstream.serve("sigmets.cache.json.gz", try Fixture.data("awc/sigmets.cache.json.gz"))
            try TestGateway.serveRecorded(upstream)
            for feed in IngestLifecycle.feeds() {
                #expect(await FeedTests.run(feed, app) == 0)
            }
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA,
                                       bundleID: AppAttestFixture.bundleA, allowDevelopment: false, on: app.db,
                                       now: clock.now)
            return try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                now: clock.now).token
        }

        static func get(_ app: Application, _ path: String, token: String, headers: HTTPHeaders = [:]) async throws
            -> TestingHTTPResponse {
            var all = headers
            all.add(name: "Authorization", value: "Bearer \(token)")
            var response: TestingHTTPResponse?
            try await app.testing().test(.GET, path, headers: all) { response = $0 }
            return try #require(response)
        }

        // MARK: /v1/weather

        @Test func `Weather returns the latest METAR, TAFs and coverage per requested id`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let res = try await Self.get(app, "v1/weather?ids=NWWW,nzaa,ZZZZ,NWWW", token: token)
                #expect(res.status == .ok)
                let body = try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: res.body))
                #expect(body.schemaVersion == 1)
                #expect(Set(body.metars.map(\.station)) == ["NWWW", "NZAA"])
                #expect(Set(body.tafs.map(\.station)) == ["NWWW", "NZAA"])
                #expect(body.coverage == ["NWWW": .complete, "NZAA": .complete, "ZZZZ": Coverage.none])
                #expect(body.metars.allSatisfy { $0.source.provider == "noaa" })
                // The keys of the wire objects are exactly the contract's.
                let json = try #require(try JSONSerialization.jsonObject(with: Data(buffer: res.body)) as? [String: Any])
                let metar = try #require((json["metars"] as? [[String: Any]])?.first)
                #expect(Set(metar.keys) == ["station", "raw", "observedAt", "isCorrected", "source"])
                let taf = try #require((json["tafs"] as? [[String: Any]])?.first)
                #expect(Set(taf.keys) == ["station", "raw", "issuedAt", "validFrom", "validTo", "isAmended",
                                          "isCorrected", "isCancelled", "source"])
            }
        }

        @Test func `The previous TAF is served once a second issue has been seen`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                upstream.serve("tafs.cache.xml.gz", TestGzip.compress(FeedTests.tafXML([
                    ("TAF AMD NWWW 010900Z 0109/0209 12012KT 9999 FEW020", "NWWW", "2026-12-01T09:00:00Z",
                     "2026-12-01T09:00:00Z", "2026-12-02T09:00:00Z")])))
                #expect(await FeedTests.run(TafFeed(), app) == 0)
                let res = try await Self.get(app, "v1/weather?ids=NWWW", token: token)
                let body = try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: res.body))
                #expect(body.tafs.count == 2)
                #expect(body.tafs.first?.isAmended == true)
                #expect(body.tafs[0].issuedAt > body.tafs[1].issuedAt)
            }
        }

        @Test(arguments: [("ids=", "ids is required"), ("ids=NWWW,TOOLONG", "invalid id"), ("ids=NW!W", "invalid id"),
                          ("ids=NWWW&since=yesterday", "since")])
        func `Malformed weather queries answer 400`(_ query: String, _ message: String) async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let res = try await Self.get(app, "v1/weather?\(query)", token: token)
                #expect(res.status == .badRequest)
                let body = try WireJSON.decoder().decode(ErrorBody.self, from: Data(buffer: res.body))
                #expect(body.error.code == "bad_request")
                #expect(body.error.message.contains(message))
            }
        }

        @Test func `301 ids answer 400 and 300 are accepted`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let ids = (0 ..< 301).map { String(format: "K%03d", $0) }
                #expect(try await Self.get(app, "v1/weather?ids=\(ids.joined(separator: ","))", token: token).status
                    == .badRequest)
                let ok = try await Self.get(app, "v1/weather?ids=\(ids.prefix(300).joined(separator: ","))",
                                            token: token)
                #expect(ok.status == .ok)
                let body = try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: ok.body))
                #expect(body.coverage.count == 300)
            }
        }

        @Test func `Since filters items but not coverage, and a failing feed gives failed coverage`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let later = try await Self.get(app, "v1/weather?ids=NWWW&since=2026-12-01T08:00:00Z", token: token)
                let body = try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: later.body))
                #expect(body.metars.isEmpty && body.tafs.isEmpty)
                #expect(body.coverage["NWWW"] == .complete)

                let sql = app.db as! any SQLDatabase
                try await sql.raw("UPDATE feed_state SET consecutive_failures = 3 WHERE feed = 'metar'").run()
                let failing = try await Self.get(app, "v1/weather?ids=NWWW", token: token)
                let failed = try WireJSON.decoder().decode(WeatherResponse.self, from: Data(buffer: failing.body))
                #expect(failed.coverage["NWWW"] == .failed)
            }
        }

        // MARK: /v1/sigmets

        /// Auckland, Nadi, Honolulu, San Francisco: across 180°.
        static let pacificRoute = "rc{`Fc_zi`@khotBc|dOctnmFzc|}~@gsnbB{z}wE"

        /// Computed independently (dense sampling on the sphere, see LEARNING.md) from the fixture set with the
        /// edge cases, at 200 NM. NFFF-03 (a and b) lie within 200 NM but are cancelled by the edge file's CNL.
        static let expectedOnRoute: Set<String> = [
            "KZAK-ECHO20-1796103900-a", "KSFO-WHISKEY1-1796106540-a", "NZZO-21-1796104800-a",  // gitleaks:allow (SIGMET ids)
            "KMKC-2W-1796108100-a", "NZZC-19-1796108340-a", "NZZO-12-1796100000-a",
        ]

        @Test func `A corridor across the Pacific returns exactly the expected SIGMETs`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                upstream.serve("sigmets.cache.json.gz", try Fixture.data("awc/sigmets-edge.json.gz"))
                #expect(await FeedTests.run(SigmetFeed(), app) == 0)
                let corridor = try #require(Self.pacificRoute.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
                let res = try await Self.get(app, "v1/sigmets?corridor=\(corridor)&halfWidthNM=200", token: token)
                #expect(res.status == .ok)
                let body = try WireJSON.decoder().decode(SigmetsResponse.self, from: Data(buffer: res.body))
                #expect(Set(body.sigmets.map(\.id)) == Self.expectedOnRoute)
                #expect(body.complete)
                let across = try #require(body.sigmets.first { $0.id == "NZZO-21-1796104800-a" })
                guard case .polygon(let ring) = across.area else {
                    Issue.record("expected a polygon")
                    return
                }
                #expect(ring == [[-20, 178], [-20, -178], [-24, -178], [-24, 178]])
                #expect(across.baseFL == 300 && across.topFL == 400)
                #expect(across.movement == "MOV E 20KT NC")
                #expect(across.phenomenon == "SEV TURB")
            }
        }

        @Test func `Without a corridor the whole active set is returned`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let res = try await Self.get(app, "v1/sigmets", token: token)
                let body = try WireJSON.decoder().decode(SigmetsResponse.self, from: Data(buffer: res.body))
                let areas = try AWCSigmetJSON.parse(try Fixture.data("awc/sigmets.cache.json")).records
                    .flatMap(AWCSigmetJSON.areas(of:)).filter { $0.sigmet.validTo > clock.now }
                #expect(Set(body.sigmets.map(\.id)) == Set(areas.map(\.wireID)))
                #expect(body.sigmets.allSatisfy { !$0.isCancelled })
                #expect(try await Self.get(app, "v1/sigmets?corridor=%21%21", token: token).status == .badRequest)
                #expect(try await Self.get(app, "v1/sigmets?halfWidthNM=0", token: token).status == .badRequest)
            }
        }

        @Test func `A repeated weather request with its ETag answers 304`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let token = try await prepare(app)
                let first = try await Self.get(app, "v1/weather?ids=NWWW,NZAA", token: token)
                let etag = try #require(first.headers.first(name: .eTag))
                let again = try await Self.get(app, "v1/weather?ids=NWWW,NZAA", token: token,
                                               headers: ["If-None-Match": etag])
                #expect(again.status == .notModified)
                #expect(again.body.readableBytes == 0)
            }
        }
    }
}
