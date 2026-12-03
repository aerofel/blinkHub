import BlinkHubCore
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

extension DatabaseTests {
    /// The SIGMET gap filler (plan §21 B): gateway SIGMETs are stored only when the AWC feed lacks them, and end when
    /// it catches up.
    @Suite struct SigmetGatewayTests {
        let upstream = StubUpstream()
        /// 2026-12-03T03:00:00Z, shortly after the gateway fixtures were recorded.
        let clock = TestClock(Date(timeIntervalSince1970: 1_796_266_800))

        var dependencies: Dependencies {
            var d = Dependencies()
            d.upstream = upstream
            d.now = clock.function
            d.deviceRequestsPerMinute = 1000
            return d
        }

        func serveGateway() throws {
            func file(_ name: String) throws -> Data { try Fixture.data("gateway-sigmet/\(name)") }
            upstream.serve("/ws/", TestGateway.listing([
                ("wsau21.ymmc..txt", "03-Dec-2026 02:45"), ("wslb31.olba..txt", "03-Dec-2026 01:53"),
                ("wsus31.kkci.sig.e.txt", "03-Dec-2026 01:55"), ("wsjd20.ojam..txt", "03-Dec-2026 00:00"),
                ("wspn03.kkci.sig.p0c.txt", "02-Dec-2026 23:21"), ("wsxx01.old..txt", "01-Dec-2026 10:00"),
            ]))
            upstream.serve("/wv/", TestGateway.listing([("wvph31.rpll..txt", "02-Dec-2026 23:29")]))
            upstream.serve("/wc/", TestGateway.listing([("wsvs31.vvgl..txt", "03-Dec-2026 00:35")]))
            for name in ["wsau21.ymmc..txt", "wslb31.olba..txt", "wsus31.kkci.sig.e.txt", "wsjd20.ojam..txt",
                         "wspn03.kkci.sig.p0c.txt", "wvph31.rpll..txt", "wsvs31.vvgl..txt"] {
                upstream.serve("/\(name)", try file(name))
            }
        }

        /// The AWC copy of a gateway bulletin, as the AWC feed would store it.
        func storeAWCCopy(_ app: Application, _ name: String) async throws {
            let text = String(decoding: try Fixture.data("gateway-sigmet/\(name)"), as: UTF8.self)
            guard case .sigmet(let s) = try SigmetText.parse(text, reference: clock.now) else { return }
            let inputs = AWCSigmetJSON.areas(of: s).map { SigmetFeed.input($0, fetchedAt: clock.now) }
            _ = try await ProductWriter(database: app.db, now: clock.function).write { w in
                _ = try await w.upsert(inputs)
                try await SigmetGatewayFeed.endCovered(in: &w, at: clock.now)
                return w.stats
            }
        }

        static func sigmets(_ app: Application) async throws -> [(id: String, source: Int, status: String)] {
            let sql = app.db as! any SQLDatabase
            return try await sql.raw("""
                SELECT natural_key, source_id, status FROM product WHERE kind = 'sigmet' ORDER BY natural_key
                """).all().map {
                (try $0.decode(column: "natural_key", as: String.self), try $0.decode(column: "source_id", as: Int.self),
                 try $0.decode(column: "status", as: String.self))
            }
        }

        @Test func `Only SIGMETs missing from the AWC feed are stored, and end when it catches up`() async throws {
            try serveGateway()
            try await withTestApp(dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                try await storeAWCCopy(app, "wsau21.ymmc..txt")  // the AWC feed already has YMMM K05

                #expect(await FeedTests.run(SigmetGatewayFeed(), app) == 0)
                let stored = try await Self.sigmets(app)
                let gateway = stored.filter { $0.source == Int(SourceID.noaaTG) }
                // Beirut, Manila (VA) and Ho Chi Minh; not YMMM (AWC has it), not the WST outlook, the NIL bulletin,
                // the expired cancellation or the file older than 12 h.
                #expect(gateway.map { $0.id.split(separator: "-").first.map(String.init) ?? "" } == ["OLBA", "RPHI", "VVHM"])
                #expect(gateway.allSatisfy { $0.id.hasSuffix("-ga") && $0.status == "active" })
                #expect(!upstream.requests.contains { $0.url.hasSuffix("wsxx01.old..txt") })

                // Served like any SIGMET, with the gateway as source.
                _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA,
                                           bundleID: AppAttestFixture.bundleA, allowDevelopment: false, on: app.db,
                                           now: clock.now)
                let device = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                          now: clock.now)
                try await app.testing().test(.GET, "v1/sigmets", headers: ["Authorization": "Bearer \(device.token)"]) { res in
                    let body = try WireJSON.decoder().decode(SigmetsResponse.self, from: Data(buffer: res.body))
                    let olba = try #require(body.sigmets.first { $0.fir == "OLBA" })
                    #expect(olba.source.provider == "noaa-tg")
                    #expect(olba.phenomenon == "EMBD TS")
                    #expect(body.notices == ["supplementary", "noaa", "noaa-tg"])
                }

                // A second run with unchanged listings fetches no file.
                let before = upstream.requests.count
                #expect(await FeedTests.run(SigmetGatewayFeed(), app) == 0)
                #expect(upstream.requests.count - before == 3)

                // The AWC feed catches up with Beirut: the gateway copy ends, the AWC copy is the one served.
                try await storeAWCCopy(app, "wslb31.olba..txt")
                let after = try await Self.sigmets(app).filter { $0.id.hasPrefix("OLBA-") }
                #expect(after.map(\.status).sorted() == ["active", "superseded"])
                #expect(after.first { $0.source == Int(SourceID.noaaAWC) }?.status == "active")
            }
        }
    }
}
