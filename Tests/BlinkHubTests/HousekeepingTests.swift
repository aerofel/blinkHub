import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor

@testable import blinkhub

extension DatabaseTests {
    @Suite struct HousekeepingTests {
        let clock = TestClock()
        static let hour: TimeInterval = 3600

        var dependencies: Dependencies {
            var d = Dependencies()
            d.now = clock.function
            return d
        }

        static func taf(_ station: String, issued: Date) -> ProductInput {
            ProductInput(kind: "taf", sourceID: SourceID.noaaAWC, naturalKey: "\(station)|\(issued.timeIntervalSince1970)|",
                         locationICAO: station, raw: "TAF \(station) \(issued.timeIntervalSince1970)", issuedAt: issued,
                         validFrom: issued, validTo: issued + 24 * hour, fetchedAt: issued,
                         typed: .taf(TafRow(station: station, issuedAt: issued, validFrom: issued, validTo: issued + 24 * hour,
                                            isAmended: false, isCorrected: false, isCancelled: false)))
        }

        @Test func `A product past valid_to becomes expired with a new change number`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let writer = ProductWriter(database: app.db, now: clock.function)
                var p = ProductInput(kind: "sigmet", sourceID: SourceID.noaaAWC, naturalKey: "S-1", locationICAO: "NFFF",
                                     raw: "SIGMET", issuedAt: clock.now, validFrom: clock.now,
                                     validTo: clock.now + Self.hour, fetchedAt: clock.now)
                let ids = try await writer.write { [p] w in try await w.upsert([p]) }.map(\.productID)
                p.naturalKey = "S-2"
                p.validTo = clock.now + 3 * Self.hour
                _ = try await writer.write { [p] w in try await w.upsert([p]) }
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))

                #expect(try await housekeeping.expire() == 0)
                clock.advance(2 * Self.hour)
                #expect(try await housekeeping.expire() == 1)
                let expired = try #require(try await ProductModel.find(ids[0], on: app.db))
                #expect(expired.status == "expired")
                #expect(expired.changeSeq == 3)
                #expect(try await housekeeping.expire() == 0)
            }
        }

        @Test func `Purge deletes past retention and keeps the latest and previous TAF of a station`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                let writer = ProductWriter(database: app.db, now: clock.function)
                let start = clock.now
                // Four TAFs six hours apart, then three days later the purge runs: all are past valid_to + 24 h.
                let tafs = (0 ..< 4).map { Self.taf("NWWW", issued: start + Double($0) * 6 * Self.hour) }
                    + [Self.taf("NZAA", issued: start)]
                _ = try await writer.write { w in
                    _ = try await w.upsert(tafs)
                    try await w.keepLatestActive(kind: "taf", sourceID: SourceID.noaaAWC, locations: ["NWWW", "NZAA"])
                }
                let metar = ProductInput(kind: "metar", sourceID: SourceID.noaaAWC, naturalKey: "M-old", locationICAO: "NWWW",
                                         raw: "METAR", issuedAt: start, validFrom: start, validTo: nil, fetchedAt: start)
                _ = try await writer.write { w in try await w.upsert([metar]) }
                let sql = app.db as! any SQLDatabase
                try await sql.raw("""
                    INSERT INTO ingestion_run (source_id, feed, started_at, status)
                    VALUES (1, 'metar', \(bind: start - 91 * 24 * Self.hour), 'ok'), (1, 'metar', \(bind: start), 'ok')
                    """).run()
                _ = try await DeviceCredentials.createChallenge(purpose: "attest", lifetime: 300, on: app.db, now: start)

                clock.advance(3 * 24 * Self.hour)
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))
                let counts = try await housekeeping.purge()
                #expect(counts.metar == 1)
                #expect(counts.taf == 2)
                #expect(counts.challenges == 1)
                #expect(counts.runs == 1)
                let kept = try await TafModel.query(on: app.db).filter(\.$station == "NWWW").sort(\.$issuedAt).all()
                #expect(kept.map(\.issuedAt) == [start + 12 * Self.hour, start + 18 * Self.hour])
                #expect(try await TafModel.query(on: app.db).filter(\.$station == "NZAA").count() == 1)
            }
        }
    }
}
