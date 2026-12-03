import BlinkHubCore
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

extension DatabaseTests {
    /// Phase 6: `/meta` carries the notices and each feed's last successful check; subscription answers carry the
    /// notice ids and feed times of their products.
    @Suite struct NoticeAPITests {
        let clock = TestClock()

        static func setFeeds(_ app: Application, _ rows: [(UInt16, String, Date)]) async throws {
            let sql = app.db as! any SQLDatabase
            for (source, feed, at) in rows {
                try await sql.raw("""
                    INSERT INTO feed_state (source_id, feed, last_ok_at) VALUES (\(bind: source), \(bind: feed), \(bind: at))
                    """).run()
            }
        }

        @Test func `Meta lists the notices and every served feed's last check, to the minute`() async throws {
            var deps = Dependencies()
            deps.now = clock.function
            try await withTestApp(dependencies: deps) { app in
                try await TestDatabase.reset(app)
                let t = clock.now
                try await Self.setFeeds(app, [(SourceID.noaaAWC, "metar", t - 75), (SourceID.noaaAWC, "stations", t),
                                              (SourceID.noaaTG, "advisory", t - 290)])
                try await app.testing().test(.GET, "v1/meta") { res in
                    #expect(res.status == .ok)
                    let meta = try WireJSON.decoder().decode(MetaResponse.self, from: Data(buffer: res.body))
                    #expect(meta.notices == Notices.block)
                    #expect(meta.feeds.map(\.feed) == ["metar", "taf", "sigmet", "sigmet-gateway", "advisory"])  // NOTAMs off
                    #expect(meta.feeds.first { $0.feed == "metar" }
                        == FeedStatus(feed: "metar", provider: "noaa", updatedAt: Notices.minute(t - 75)))
                    #expect(meta.feeds.first { $0.feed == "advisory" }?.provider == "noaa-tg")
                    #expect(meta.feeds.first { $0.feed == "taf" }?.updatedAt == nil)
                }
            }
        }
    }
}

extension DatabaseTests.SubscriptionTests {
    @Test func `Snapshot and changes carry the notices and feed times of the subscription's products`() async throws {
        try await withTestApp(dependencies: dependencies) { app in
            let (token, _) = try await prepare(app)
            let t = clock.now
            try await DatabaseTests.NoticeAPITests.setFeeds(app, [
                (SourceID.noaaAWC, "metar", t - 30), (SourceID.noaaAWC, "taf", t - 200),
                (SourceID.noaaAWC, "sigmet", t - 40), (SourceID.faaNMS, "notam", t - 100),
                (SourceID.noaaTG, "advisory", t - 250),
            ])
            var body = request()
            body.products = ["metar", "notam"]
            let sub = try await subscribe(app, token: token, body)
            let snap = try await snapshot(app, sub.subscriptionID, token: token)
            #expect(snap.notices == ["supplementary", "noaa", "faa-nms"])
            #expect(snap.feeds == ["metar": Notices.minute(t - 30), "notam": Notices.minute(t - 100)])
            let changes = try await changes(app, sub.subscriptionID, after: snap.lastSeq, token: token)
            #expect(changes.feeds == snap.feeds)

            let all = try await subscribe(app, token: token, key: "flight-2")
            #expect(try await snapshot(app, all.subscriptionID, token: token).feeds.keys.sorted()
                == ["advisory", "metar", "notam", "sigmet", "taf"])
        }
    }
}
