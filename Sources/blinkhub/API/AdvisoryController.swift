import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /v1/advisories[?types=vaa,tca][&corridor=…&halfWidthNM=300][&includeTest=true][&cursor=…]` (plan §3.4,
/// §17 task 11).
///
/// Without a cursor, or when the filters differ from the cursor's (`fullReload: true`), the advisories in effect.
/// With one, those new or changed since it; `removed` lists the ids that ended or no longer match. With a corridor,
/// an advisory matches when an area polygon, its position, its track or its CB radius comes within the half-width.
/// Test and exercise messages are left out unless `includeTest=true`.
struct AdvisoryController: RouteCollection {
    static let types = ["vaa", "tca"]

    func boot(routes: any RoutesBuilder) throws {
        routes.get("advisories", use: advisories)
    }

    struct Filter: Sendable {
        var types: [String]
        var corridor: Corridor?
        var corridorText: String
        var halfWidthNM: Int
        var includeTest: Bool

        /// 16 hex characters identifying the filters, carried in the cursor.
        var key: String {
            let text = "\(types.joined(separator: ","))|\(corridorText)|\(halfWidthNM)|\(includeTest)"
            return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }

        func matches(_ a: Advisory) -> Bool {
            guard includeTest || !a.isTest else { return false }
            guard let corridor else { return true }
            let width = Double(halfWidthNM)
            func point(_ pair: [Double]) -> GeoPoint { GeoPoint(lat: pair[0], lon: pair[1]) }
            for area in a.areas {
                if let ring = area.polygon,
                   corridor.intersects(polygon: GeoPolygon(ring: ring.map(point)), within: width) { return true }
                if let radius = area.radiusNM, let p = a.position,
                   corridor.isNear(point(p), within: width + Double(radius)) { return true }
            }
            let points = (a.position.map { [$0] } ?? []) + a.track.compactMap(\.position)
            return points.contains { corridor.isNear(point($0), within: width) }
        }
    }

    func advisories(req: Request) async throws -> AdvisoriesResponse {
        let filter = try Self.filter(req)
        let cursor = try req.query[String.self, at: "cursor"].map { t throws -> AdvisoryCursor in
            guard let c = AdvisoryCursor(t) else { throw APIError.badRequest("cursor is not valid") }
            return c
        }
        let now = req.hub.now()

        // One snapshot: the change number and the rows are read in the same transaction.
        let answer = try await req.db.transaction { tx -> (seq: UInt64, full: Bool, items: [Advisory], removed: [String]) in
            let sql = tx as! any SQLDatabase
            let seq = try await NotamQuery.changeSeq(sql)
            if let cursor {
                if cursor.seq < (try await Self.purgeHorizon(sql)) {
                    throw APIError(status: .gone, code: "cursor_expired", message: "cursor too old: reload without it")
                }
                if cursor.filter == filter.key, cursor.seq <= seq {
                    var items: [Advisory] = [], removed: [String] = []
                    for row in try await Self.changes(filter.types, after: cursor.seq, upTo: seq, on: sql)
                    where filter.includeTest || !row.advisory.isTest {
                        if row.active, row.advisory.validTo > now, filter.matches(row.advisory) {
                            items.append(row.advisory)
                        } else {
                            removed.append(row.advisory.id)
                        }
                    }
                    return (seq, false, items, removed)
                }
            }
            let current = try await Self.current(filter.types, on: sql, now: now).map(\.advisory).filter(filter.matches)
            return (seq, true, current, [])
        }
        let health = try await FeedHealth.read(sourceID: SourceID.noaaTG, feed: "advisory", on: req.db)
        return AdvisoriesResponse(advisories: answer.items, removed: answer.removed,
                                  cursor: AdvisoryCursor(seq: answer.seq, filter: filter.key).text,
                                  fullReload: answer.full, complete: health.lastOK != nil && health.failures == 0)
    }

    static func filter(_ req: Request) throws -> Filter {
        var types = Self.types
        if let text = req.query[String.self, at: "types"] {
            let list = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard !list.isEmpty, list.allSatisfy(Self.types.contains) else {
                throw APIError.badRequest("types is a list of vaa, tca")
            }
            types = Self.types.filter(list.contains)
        }
        var corridor: Corridor? = nil
        let corridorText = req.query[String.self, at: "corridor"] ?? ""
        if !corridorText.isEmpty {
            guard let c = Corridor(encodedPolyline: corridorText) else {
                throw APIError.badRequest("corridor is not an encoded polyline")
            }
            corridor = c
        }
        let halfWidth = req.query[Int.self, at: "halfWidthNM"] ?? SigmetController.defaultHalfWidthNM
        guard (1 ... SigmetController.maxHalfWidthNM).contains(halfWidth) else {
            throw APIError.badRequest("halfWidthNM is between 1 and \(SigmetController.maxHalfWidthNM)")
        }
        let includeTest: Bool
        switch req.query[String.self, at: "includeTest"]?.lowercased() {
        case nil, "false", "0": includeTest = false
        case "true", "1": includeTest = true
        default: throw APIError.badRequest("includeTest is true or false")
        }
        return Filter(types: types, corridor: corridor, corridorText: corridor == nil ? "" : corridorText,
                      halfWidthNM: halfWidth, includeTest: includeTest)
    }

    // MARK: - SQL

    struct Row {
        var advisory: Advisory
        var active: Bool
    }

    static let columns: SQLQueryString = """
        p.kind, p.raw, p.fetched_at, p.source_id, p.status, p.valid_to, p.is_test, p.attrs, a.wire_id, a.centre,
        a.issuer, a.wmo_header, a.subject, a.advisory_number, a.issued_at, a.next_at, a.is_final, a.position_lat,
        a.position_lon
        """

    static let order: SQLQueryString = "ORDER BY a.centre, a.issued_at, p.id"

    /// Active advisories still valid.
    static func current(_ types: [String], on sql: any SQLDatabase, now: Date) async throws -> [Row] {
        try await sql.raw("""
            SELECT \(columns) FROM product p JOIN advisory a ON a.product_id = p.id
            WHERE p.kind IN (\(binds: types)) AND p.status = 'active' AND p.valid_to > \(bind: now)
            \(order)
            """).all().map(row)
    }

    /// Every advisory whose change number is in (after, upTo], whatever its status.
    static func changes(_ types: [String], after: UInt64, upTo: UInt64, on sql: any SQLDatabase) async throws -> [Row] {
        try await sql.raw("""
            SELECT \(columns) FROM product p JOIN advisory a ON a.product_id = p.id
            WHERE p.kind IN (\(binds: types)) AND p.change_seq > \(bind: after) AND p.change_seq <= \(bind: upTo)
            \(order)
            """).all().map(row)
    }

    static func purgeHorizon(_ sql: any SQLDatabase) async throws -> UInt64 {
        try await sql.raw("""
            SELECT change_seq FROM worker_state WHERE name = \(bind: Housekeeping.advisoryPurgeHorizon)
            """).all().first?.decode(column: "change_seq", as: UInt64.self) ?? 0
    }

    static func row(_ r: any SQLRow) throws -> Row {
        let attrsText = try r.decode(column: "attrs", as: String.self)
        let attrs = (try? WireJSON.decoder().decode(AdvisoryFeed.Attrs.self, from: Data(attrsText.utf8)))
            ?? AdvisoryFeed.Attrs(areas: [], track: [])
        let lat = try r.decode(column: "position_lat", as: Double?.self)
        let lon = try r.decode(column: "position_lon", as: Double?.self)
        let position: [Double]? = if let lat, let lon { [lat, lon] } else { nil }
        let advisory = Advisory(
            id: try r.decode(column: "wire_id", as: String.self),
            type: try r.decode(column: "kind", as: String.self),
            centre: try r.decode(column: "centre", as: String.self),
            issuer: try r.decode(column: "issuer", as: String.self),
            header: try r.decode(column: "wmo_header", as: String.self),
            subject: try r.decode(column: "subject", as: String.self),
            advisoryNumber: try r.decode(column: "advisory_number", as: String?.self),
            issuedAt: try r.decode(column: "issued_at", as: Date.self),
            position: position, region: attrs.region, areas: attrs.areas, track: attrs.track,
            movement: attrs.movement, intensityChange: attrs.intensityChange, pressureHPa: attrs.pressureHPa,
            maxWindKt: attrs.maxWindKt, remarks: attrs.remarks,
            nextAt: try r.decode(column: "next_at", as: Date?.self),
            validTo: try r.decode(column: "valid_to", as: Date.self),
            isTest: try r.decode(column: "is_test", as: Bool.self),
            isFinal: try r.decode(column: "is_final", as: Bool.self),
            raw: try r.decode(column: "raw", as: String.self),
            source: SourceInfo(provider: SourceID.provider(try r.decode(column: "source_id", as: UInt16.self)),
                               fetchedAt: try r.decode(column: "fetched_at", as: Date.self)))
        return Row(advisory: advisory, active: try r.decode(column: "status", as: String.self) == "active")
    }
}

/// The cursor of `GET /v1/advisories`: the change number and the filter key, as base64url of `1.<seq>.<key>`.
struct AdvisoryCursor: Equatable, Sendable {
    var seq: UInt64
    var filter: String

    var text: String {
        Data("1.\(seq).\(filter)".utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(seq: UInt64, filter: String) {
        self.seq = seq
        self.filter = filter
    }

    init?(_ text: String) {
        guard text.count <= 256 else { return nil }
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let plain = String(data: data, encoding: .utf8) else { return nil }
        let parts = plain.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "1", let seq = UInt64(parts[1]), parts[2].count == 16 else { return nil }
        self.init(seq: seq, filter: String(parts[2]))
    }
}

extension AdvisoriesResponse: Content {}
