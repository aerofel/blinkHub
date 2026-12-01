import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor

@testable import blinkhub

extension DatabaseTests {
    @Suite struct ProductWriterTests {
        static func input(_ key: String, raw: String = "raw text", location: String = "NWWW") -> ProductInput {
            ProductInput(kind: "metar", sourceID: SourceID.noaaAWC, naturalKey: key, locationICAO: location, raw: raw,
                         issuedAt: TestClock.fixtureTime, validFrom: nil, validTo: nil,
                         fetchedAt: TestClock.fixtureTime)
        }

        @Test func `Migrations create InnoDB utf8mb4 tables and are repeatable`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                try await app.autoMigrate()
                let sql = app.db as! any SQLDatabase
                for table in ["source", "ingestion_run", "feed_state", "writer_state", "worker_state", "location",
                              "watch_location", "product", "product_payload", "metar", "taf", "sigmet", "app",
                              "apns_key", "attest_challenge", "attested_key", "device", "device_token"] {
                    let row = try #require(try await sql.raw("SHOW CREATE TABLE \(ident: table)").all().first)
                    let ddl = try row.decode(column: "Create Table", as: String.self)
                    #expect(ddl.contains("ENGINE=InnoDB"), "\(table)")
                    #expect(ddl.contains("utf8mb4_unicode_ci"), "\(table)")
                }
                // Running the migration statements again changes nothing.
                try await M001_Provenance().prepare(on: app.db)
                try await M004_Weather().prepare(on: app.db)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM source") == 4)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM writer_state") == 1)
            }
        }

        @Test func `A product with JSON attrs and geometry reads back unchanged, times to the microsecond`()
            async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let issued = Date(timeIntervalSince1970: 1_796_109_300.123456)
                var p = Self.input("k1")
                p.kind = "sigmet"
                p.issuedAt = issued
                p.validTo = issued + 3600
                p.attrs = #"{"phenomenon":"EMBD TS","movement":"MOV NW 10KT NC"}"#
                p.geometry = #"{"coordinates":[[[178,-20],[-178,-20],[-178,-24],[178,-20]]],"type":"Polygon"}"#
                p.bbox = BoundingBox(minLat: -24, maxLat: -20, minLon: 178, maxLon: -178)
                let writer = ProductWriter(database: app.db, now: { issued })
                let outcomes = try await writer.write { [p] w in try await w.upsert([p]) }
                let id = try #require(outcomes.first?.productID)
                let row = try #require(try await ProductModel.find(id, on: app.db))
                #expect(row.attrs == p.attrs)
                #expect(row.geometry == p.geometry)
                #expect(row.issuedAt == issued)
                #expect(row.issuedAt?.timeIntervalSince1970 == 1_796_109_300.123456)
                #expect(row.bboxWraps)
                #expect(row.rawSHA256.data == p.rawSHA256)
                #expect(row.changeSeq == 1)
            }
        }

        @Test func `Twenty concurrent writers get strictly increasing gap-free change numbers`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let writer = ProductWriter(database: app.db, now: { TestClock.fixtureTime })
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for n in 0 ..< 20 {
                        group.addTask {
                            _ = try await writer.write { w in
                                try await w.upsert([Self.input("c\(n)-a"), Self.input("c\(n)-b")])
                            }
                        }
                    }
                    try await group.waitForAll()
                }
                let sql = app.db as! any SQLDatabase
                let rows = try await sql.raw("SELECT natural_key, change_seq FROM product ORDER BY change_seq").all()
                let seqs = try rows.map { try $0.decode(column: "change_seq", as: UInt64.self) }
                #expect(seqs == Array(1 ... 40))
                // Each writer's two products got consecutive numbers: the transactions did not interleave.
                let keys = try rows.map { try $0.decode(column: "natural_key", as: String.self) }
                for i in stride(from: 0, to: keys.count, by: 2) {
                    #expect(keys[i].dropLast(2) == keys[i + 1].dropLast(2))
                }
                #expect(try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state") == 40)
            }
        }

        @Test func `Identical data allocates no number and a change gets a new one`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let writer = ProductWriter(database: app.db, now: { TestClock.fixtureTime })
                let first = try await writer.write { w in try await w.upsert([Self.input("a"), Self.input("b")]) }
                #expect(first == [.inserted(id: first[0].productID, seq: 1), .inserted(id: first[1].productID, seq: 2)])
                let again = try await writer.write { w in try await w.upsert([Self.input("a"), Self.input("b")]) }
                #expect(again.allSatisfy { !$0.isNewOrChanged })
                let changed = try await writer.write { w in
                    try await w.upsert([Self.input("a", raw: "corrected text")])
                }
                #expect(changed == [.changed(id: first[0].productID, seq: 3)])
            }
        }

        @Test func `A thrown error leaves the counter untouched`() async throws {
            struct Boom: Error {}
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let writer = ProductWriter(database: app.db, now: { TestClock.fixtureTime })
                await #expect(throws: Boom.self) {
                    try await writer.write { w -> Int in
                        _ = try await w.upsert([Self.input("x")])
                        throw Boom()
                    }
                }
                #expect(try await TestDatabase.count(app, "SELECT change_seq AS n FROM writer_state") == 0)
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM product") == 0)
                let next = try await writer.write { w in try await w.upsert([Self.input("y")]) }
                #expect(next == [.inserted(id: next[0].productID, seq: 1)])
            }
        }
    }
}
