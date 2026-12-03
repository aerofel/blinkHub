import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /ops/v1/status`: every feed with its last success and consecutive failures, the last full NOTAM load, active
/// products per kind, the current change number and the purge horizons. Counts only: no device, app, chat or account
/// data.
struct OpsStatusController: RouteCollection {
    static let features = ["status", "weather", "notams", "notam-search", "sigmets", "advisories", "watches"]

    func boot(routes: any RoutesBuilder) throws {
        routes.get("status", use: status)
    }

    func status(req: Request) async throws -> OpsStatusResponse {
        let sql = req.db as! any SQLDatabase
        var feeds: [OpsFeedStatus] = []
        for feed in IngestLifecycle.feeds(notams: req.hub.nms != nil) {
            let health = try await FeedHealth.read(sourceID: feed.sourceID, feed: feed.name, on: req.db)
            let fullLoad = feed.name == NotamState.feed ? try await NotamState.peek(sql).lastFullPullAt : nil
            feeds.append(OpsFeedStatus(name: feed.name, source: SourceID.provider(feed.sourceID),
                                       intervalSeconds: Int(feed.schedule.interval.components.seconds),
                                       lastSuccessAt: health.lastOK, consecutiveFailures: health.failures,
                                       lastFullLoadAt: fullLoad))
        }
        var counts: [String: Int] = [:]
        for row in try await sql.raw("""
            SET STATEMENT max_statement_time=3 FOR
            SELECT kind, COUNT(*) AS n FROM product WHERE status = 'active' GROUP BY kind
            """).all() {
            counts[try row.decode(column: "kind", as: String.self)] = try row.decode(column: "n", as: Int.self)
        }
        var horizons: [String: UInt64] = [:]
        for (key, name) in [("notam", Housekeeping.notamPurgeHorizon), ("advisory", Housekeeping.advisoryPurgeHorizon)] {
            if let row = try await sql.raw("SELECT change_seq FROM worker_state WHERE name = \(bind: name)").all().first {
                horizons[key] = try row.decode(column: "change_seq", as: UInt64.self)
            }
        }
        return OpsStatusResponse(version: req.hub.config.version, publicBaseURL: req.hub.config.publicBaseURL,
                                 now: req.hub.now(), feeds: feeds, counts: counts,
                                 changeSeq: try await NotamQuery.changeSeq(sql), horizons: horizons,
                                 features: Self.features)
    }
}

extension OpsStatusResponse: Content {}
