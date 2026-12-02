import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /v1/weather?ids=…[&since=…]` (contract §4): the latest METAR and the latest and previous TAF per station,
/// with coverage for every requested id.
struct WeatherController: RouteCollection {
    /// A METAR older than this does not make a station's coverage complete.
    static let metarCurrency: TimeInterval = 3 * 3600
    /// Consecutive feed failures from which coverage is `failed`.
    static let failingAfter = 3

    func boot(routes: any RoutesBuilder) throws {
        routes.get("weather", use: weather)
    }

    func weather(req: Request) async throws -> WeatherResponse {
        let ids = try Self.parseIDs(req.query[String.self, at: "ids"])
        var since: Date? = nil
        if let text = req.query[String.self, at: "since"] {
            guard let d = ISOTime.parse(text) else { throw APIError.badRequest("since is an ISO 8601 UTC time") }
            since = d
        }
        let now = req.hub.now()
        let sql = req.db as! any SQLDatabase

        let metarRows = try await sql.raw("""
            SELECT p.raw, p.fetched_at, p.source_id, m.station, m.observed_at, m.is_corrected
            FROM product p JOIN metar m ON m.product_id = p.id
            WHERE p.kind = 'metar' AND p.status = 'active' AND p.location_icao IN (\(binds: ids))
            ORDER BY m.station
            """).all()
        let metars = try metarRows.map { row in
            Metar(station: try row.decode(column: "station", as: String.self),
                  raw: try row.decode(column: "raw", as: String.self),
                  observedAt: try row.decode(column: "observed_at", as: Date.self),
                  isCorrected: try row.decode(column: "is_corrected", as: Bool.self),
                  source: SourceInfo(provider: SourceID.provider(try row.decode(column: "source_id", as: UInt16.self)),
                                     fetchedAt: try row.decode(column: "fetched_at", as: Date.self)))
        }

        let tafRows = try await sql.raw("""
            SELECT p.id, p.raw, p.fetched_at, p.source_id, t.station, t.issued_at, t.valid_from, t.valid_to,
                   t.is_amended, t.is_corrected, t.is_cancelled
            FROM product p JOIN taf t ON t.product_id = p.id
            WHERE p.kind = 'taf' AND p.status IN ('active', 'superseded') AND t.station IN (\(binds: ids))
              AND t.valid_to > \(bind: now)
            ORDER BY t.station, t.issued_at DESC, p.id DESC
            """).all()
        var perStation: [String: Int] = [:]
        var tafs: [Taf] = []
        for row in tafRows {
            let station = try row.decode(column: "station", as: String.self)
            let n = perStation[station, default: 0]
            guard n < 2 else { continue }  // latest and previous only
            perStation[station] = n + 1
            tafs.append(Taf(
                station: station,
                raw: try row.decode(column: "raw", as: String.self),
                issuedAt: try row.decode(column: "issued_at", as: Date.self),
                validFrom: try row.decode(column: "valid_from", as: Date.self),
                validTo: try row.decode(column: "valid_to", as: Date.self),
                isAmended: try row.decode(column: "is_amended", as: Bool.self),
                isCorrected: try row.decode(column: "is_corrected", as: Bool.self),
                isCancelled: try row.decode(column: "is_cancelled", as: Bool.self),
                source: SourceInfo(provider: SourceID.provider(try row.decode(column: "source_id", as: UInt16.self)),
                                   fetchedAt: try row.decode(column: "fetched_at", as: Date.self))))
        }

        // Coverage is computed on everything held, before the `since` filter.
        let coverage = try await Self.coverage(ids: ids, metars: metars, tafs: tafs, on: req.db, now: now)

        if let since {
            return WeatherResponse(metars: metars.filter { $0.source.fetchedAt > since },
                                   tafs: tafs.filter { $0.source.fetchedAt > since }, coverage: coverage)
        }
        return WeatherResponse(metars: metars, tafs: tafs, coverage: coverage)
    }

    /// Per station: `complete` with a METAR of the last 3 h or a TAF in force, `failed` while a feed keeps failing,
    /// `none` otherwise.
    static func coverage(ids: [String], metars: [Metar], tafs: [Taf], on db: any Database, now: Date) async throws
        -> [String: Coverage] {
        let metarHealth = try await FeedHealth.read(sourceID: SourceID.noaaAWC, feed: "metar", on: db)
        let tafHealth = try await FeedHealth.read(sourceID: SourceID.noaaAWC, feed: "taf", on: db)
        let failing = metarHealth.failures >= Self.failingAfter || tafHealth.failures >= Self.failingAfter
        var current = Set(metars.filter { now.timeIntervalSince($0.observedAt) <= Self.metarCurrency }.map(\.station))
        current.formUnion(tafs.filter { $0.validFrom <= now }.map(\.station))
        var coverage: [String: Coverage] = [:]
        for id in ids {
            coverage[id] = failing ? .failed : (current.contains(id) ? .complete : Coverage.none)
        }
        return coverage
    }

    /// `ids`: 1 to 300 ICAO indicators, comma separated; upper-cased and de-duplicated in order.
    static func parseIDs(_ text: String?) throws -> [String] {
        guard let text, !text.isEmpty else { throw APIError.badRequest("ids is required") }
        var seen = Set<String>()
        var ids: [String] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let id = part.trimmingCharacters(in: .whitespaces).uppercased()
            guard isICAO(id) else { throw APIError.badRequest("invalid id '\(id.prefix(8))'") }
            if seen.insert(id).inserted { ids.append(id) }
        }
        guard ids.count <= MetaController.maxIDs else {
            throw APIError.badRequest("at most \(MetaController.maxIDs) ids")
        }
        return ids
    }
}
