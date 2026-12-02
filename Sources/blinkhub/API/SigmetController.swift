import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /v1/sigmets[?corridor=<encoded polyline>&halfWidthNM=300]` (contract §4). Without a corridor, the whole world.
/// With one, the SIGMETs whose area lies within the half-width of the route; SIGMETs without a drawable area cannot
/// be placed and are only in the world list.
struct SigmetController: RouteCollection {
    static let defaultHalfWidthNM = 300
    static let maxHalfWidthNM = 1000

    func boot(routes: any RoutesBuilder) throws {
        routes.get("sigmets", use: sigmets)
    }

    func sigmets(req: Request) async throws -> SigmetsResponse {
        var corridor: Corridor? = nil
        if let text = req.query[String.self, at: "corridor"] {
            guard let c = Corridor(encodedPolyline: text) else {
                throw APIError.badRequest("corridor is not an encoded polyline")
            }
            corridor = c
        }
        let halfWidth = req.query[Int.self, at: "halfWidthNM"] ?? Self.defaultHalfWidthNM
        guard (1 ... Self.maxHalfWidthNM).contains(halfWidth) else {
            throw APIError.badRequest("halfWidthNM is between 1 and \(Self.maxHalfWidthNM)")
        }
        let now = req.hub.now()
        let db = req.db
        let entries = try await req.hub.sigmetCache.current(now: now) {
            try await Self.load(on: db, now: now)
        }
        var selected = entries.filter { $0.sigmet.validTo > now }
        if let corridor {
            selected = selected.filter { entry in
                guard let polygon = entry.polygon else { return false }
                return corridor.intersects(polygon: polygon, within: Double(halfWidth))
            }
        }
        let health = try await FeedHealth.read(sourceID: SourceID.noaaAWC, feed: "sigmet", on: req.db)
        return SigmetsResponse(sigmets: selected.map(\.sigmet), complete: health.lastOK != nil && health.failures == 0)
    }

    /// The active SIGMET areas (cancellation bulletins themselves are not hazards and are left out).
    static func load(on db: any Database, now: Date) async throws -> [SigmetCache.Entry] {
        let sql = db as! any SQLDatabase
        let rows = try await sql.raw("""
            SELECT \(columns) FROM product p JOIN sigmet s ON s.product_id = p.id
            WHERE p.kind = 'sigmet' AND p.status = 'active' AND s.cancels_series IS NULL AND s.valid_to > \(bind: now)
            ORDER BY s.fir, s.wire_id
            """).all()
        return try rows.map(entry)
    }

    static let columns: SQLQueryString = """
        p.raw, p.fetched_at, p.source_id, p.attrs, p.geometry, s.wire_id, s.fir, s.series, s.base_fl, s.top_fl,
        s.valid_from, s.valid_to, s.undrawn
        """

    static func entry(_ row: any SQLRow) throws -> SigmetCache.Entry {
        let attrsText = try row.decode(column: "attrs", as: String.self)
        let attrs = (try? JSONDecoder().decode([String: String].self, from: Data(attrsText.utf8))) ?? [:]
        let polygon = try row.decode(column: "geometry", as: String?.self).flatMap(GeoJSONPolygon.ring(from:))
        let undrawn = try row.decode(column: "undrawn", as: String?.self) ?? ""
        let area: SigmetArea = polygon.map { .polygon($0.ring.map { [$0.lat, $0.lon] }) } ?? .undrawn(undrawn)
        let sigmet = Sigmet(
            id: try row.decode(column: "wire_id", as: String.self),
            fir: try row.decode(column: "fir", as: String.self),
            sequence: try row.decode(column: "series", as: String.self),
            phenomenon: attrs["phenomenon"] ?? "UNK",
            area: area,
            baseFL: try row.decode(column: "base_fl", as: Int?.self),
            topFL: try row.decode(column: "top_fl", as: Int?.self),
            validFrom: try row.decode(column: "valid_from", as: Date.self),
            validTo: try row.decode(column: "valid_to", as: Date.self),
            movement: attrs["movement"],
            isCancelled: false,
            raw: try row.decode(column: "raw", as: String.self),
            source: SourceInfo(provider: SourceID.provider(try row.decode(column: "source_id", as: UInt16.self)),
                               fetchedAt: try row.decode(column: "fetched_at", as: Date.self)))
        return SigmetCache.Entry(sigmet: sigmet, polygon: polygon)
    }
}

/// Reads the stored GeoJSON polygon (`[lon, lat]`, closed ring) back into an open ring.
enum GeoJSONPolygon {
    struct Shape: Decodable {
        var type: String
        var coordinates: [[[Double]]]
    }

    static func ring(from json: String) -> GeoPolygon? {
        guard let shape = try? JSONDecoder().decode(Shape.self, from: Data(json.utf8)), shape.type == "Polygon",
              let outer = shape.coordinates.first
        else { return nil }
        let points = outer.compactMap { $0.count >= 2 ? GeoPoint(lat: $0[1], lon: $0[0]) : nil }
        let polygon = GeoPolygon(ring: points)
        return polygon.ring.count >= 3 ? polygon : nil
    }
}
