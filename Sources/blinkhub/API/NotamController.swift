import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /v1/notams?locations=…&firs=…[&cursor=…]` (contract §4, plan §6.6, §16 task 10).
///
/// - `locations`: NOTAMs whose item A is one of these indicators (aerodromes, or a FIR used as item A).
/// - `firs`: NOTAMs whose item A is the FIR, or whose Q-line FIR is it with an en-route or warning scope (`E`/`W`).
///
/// Without a cursor, or when a list grew since the cursor, the answer is the whole set in effect (`fullReload:
/// true`). Otherwise it holds what changed since the cursor: NOTAMs new or changed (NOTAMC included) in `notams`, those
/// that ended in `removed`. A cursor older than the purge of ended NOTAMs answers 410.
struct NotamController: RouteCollection {
    static let failingAfter = 3
    /// No successful provider run for this long: coverage `failed`.
    static let staleAfter: TimeInterval = 30 * 60

    func boot(routes: any RoutesBuilder) throws {
        routes.get("notams", use: notams)
    }

    func notams(req: Request) async throws -> NotamsResponse {
        let locations = try Self.parseList(req.query[String.self, at: "locations"], name: "locations")
        let firs = try Self.parseList(req.query[String.self, at: "firs"], name: "firs")
        guard !locations.isEmpty || !firs.isEmpty else { throw APIError.badRequest("locations or firs is required") }
        guard locations.count + firs.count <= MetaController.maxIDs else {
            throw APIError.badRequest("at most \(MetaController.maxIDs) locations and firs together")
        }
        let text = req.query[String.self, at: "cursor"]
        let cursor = try text.map { t throws -> NotamCursor in
            guard let c = NotamCursor(t) else { throw APIError.badRequest("cursor is not valid") }
            return c
        }
        let (corridor, corridorKey, halfWidth) = try Self.corridor(req)
        let scope = NotamQuery.Scope(locations: locations, firs: firs)
        // The corridor filter (plan §19): NOTAMs selected through a FIR only when their footprint is near the route.
        let filter = SubscriptionScope(airports: locations, firs: firs, corridor: corridor, halfWidthNM: halfWidth,
                                       products: ["notam"])
        let now = req.hub.now()
        let configured = req.hub.nms != nil

        // One snapshot: the change number and the rows are read in the same transaction.
        let answer = try await req.db.transaction { tx -> (seq: UInt64, full: Bool, notams: [Notam], removed: [NotamRemoval]) in
            let sql = tx as! any SQLDatabase
            let seq = try await NotamQuery.changeSeq(sql)
            if let cursor {
                if cursor.seq < (try await NotamQuery.purgeHorizon(sql)) {
                    throw APIError(status: .gone, code: "cursor_expired", message: "cursor too old: reload without it")
                }
                let grew = !Set(locations).isSubset(of: cursor.locations) || !Set(firs).isSubset(of: cursor.firs)
                if !grew, cursor.corridor == corridorKey, cursor.seq <= seq {
                    let rows = try await StoredItems.notams("""
                        p.change_seq > \(bind: cursor.seq) AND p.change_seq <= \(bind: seq) AND \(NotamQuery.matches(scope))
                        """, on: sql)
                    var notams: [Notam] = [], removed: [NotamRemoval] = []
                    for stored in rows {
                        guard case .notam(let notam) = stored.item else { continue }
                        let row = NotamQuery.Row(notam: notam, status: stored.status)
                        if row.inEffect(now), filter.matches(stored) { notams.append(notam) } else { removed.append(row.removal) }
                    }
                    return (seq, false, NotamQuery.unique(notams), removed)
                }
            }
            let rows = try await StoredItems.notams("""
                p.status = 'active' AND n.type <> 'C' AND \(NotamQuery.inForce(now)) AND \(NotamQuery.matches(scope))
                """, on: sql)
            let current = rows.filter(filter.matches).compactMap { s -> Notam? in
                if case .notam(let n) = s.item { n } else { nil }
            }
            return (seq, true, NotamQuery.unique(current), [])
        }

        let coverage = configured ? try await Self.coverage(on: req.db, now: now) : Coverage.none
        var perLocation: [String: Coverage] = [:]
        for id in locations + firs { perLocation[id] = coverage }
        return NotamsResponse(notams: answer.notams, removed: answer.removed,
                              cursor: NotamCursor(seq: answer.seq, locations: locations, firs: firs, corridor: corridorKey).text,
                              fullReload: answer.full, coverage: perLocation)
    }

    /// One provider for every location: `complete` once a full load has been applied and the feed is healthy,
    /// `partial` before the first full load, `failed` when the feed keeps failing or has been silent.
    static func coverage(on db: any Database, now: Date) async throws -> Coverage {
        let health = try await FeedHealth.read(sourceID: SourceID.faaNMS, feed: NotamState.feed, on: db)
        guard let ok = health.lastOK, health.failures < failingAfter, now.timeIntervalSince(ok) < staleAfter else {
            return .failed
        }
        let state = try await NotamState.peek(db as! any SQLDatabase)
        return state.lastFullFileAt == nil ? .partial : .complete
    }

    /// `corridor` (encoded polyline) and `halfWidthNM`, and the 16-hex key of both carried in the cursor ("" without
    /// a corridor).
    static func corridor(_ req: Request) throws -> (Corridor?, String, Int) {
        let halfWidth = req.query[Int.self, at: "halfWidthNM"] ?? SigmetController.defaultHalfWidthNM
        guard (1 ... SigmetController.maxHalfWidthNM).contains(halfWidth) else {
            throw APIError.badRequest("halfWidthNM is between 1 and \(SigmetController.maxHalfWidthNM)")
        }
        guard let text = req.query[String.self, at: "corridor"], !text.isEmpty else { return (nil, "", halfWidth) }
        guard let corridor = Corridor(encodedPolyline: text), corridor.polyline.count >= 2 else {
            throw APIError.badRequest("corridor is an encoded polyline of at least two points")
        }
        let key = SHA256.hash(data: Data("\(text)|\(halfWidth)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return (corridor, key, halfWidth)
    }

    /// A comma-separated list of ICAO indicators, upper-cased, de-duplicated in order; absent or empty is empty.
    static func parseList(_ text: String?, name: String) throws -> [String] {
        guard let text, !text.isEmpty else { return [] }
        var seen = Set<String>(), out: [String] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let id = part.trimmingCharacters(in: .whitespaces).uppercased()
            guard isICAO(id) else { throw APIError.badRequest("invalid \(name) entry '\(id.prefix(8))'") }
            if seen.insert(id).inserted { out.append(id) }
        }
        return out
    }
}

/// The cursor of `GET /v1/notams`: the change number, both lists and the corridor key, as base64url of
/// `1.<seq>.<locations>.<firs>[.<corridor key>]` (indicators concatenated, four characters each; no fifth part without
/// a corridor, so cursors issued before the corridor filter stay valid). Opaque to the client.
struct NotamCursor: Equatable, Sendable {
    var seq: UInt64
    var locations: [String]
    var firs: [String]
    var corridor = ""

    var text: String {
        let plain = "1.\(seq).\(locations.joined()).\(firs.joined())" + (corridor.isEmpty ? "" : ".\(corridor)")
        return Data(plain.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(seq: UInt64, locations: [String], firs: [String], corridor: String = "") {
        self.seq = seq
        self.locations = locations
        self.firs = firs
        self.corridor = corridor
    }

    init?(_ text: String) {
        guard text.count <= 4096 else { return nil }
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let plain = String(data: data, encoding: .utf8) else { return nil }
        let parts = plain.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 || parts.count == 5, parts[0] == "1", let seq = UInt64(parts[1]) else { return nil }
        let corridor = parts.count == 5 ? String(parts[4]) : ""
        guard corridor.isEmpty || (corridor.count == 16 && corridor.allSatisfy(\.isHexDigit)) else { return nil }
        func codes(_ s: Substring) -> [String]? {
            guard s.count % 4 == 0 else { return nil }
            let chars = Array(s)
            let list = stride(from: 0, to: chars.count, by: 4).map { String(chars[$0 ..< $0 + 4]) }
            return list.allSatisfy { isICAO($0) } ? list : nil
        }
        guard let locations = codes(parts[2]), let firs = codes(parts[3]) else { return nil }
        self.init(seq: seq, locations: locations, firs: firs, corridor: corridor)
    }
}

/// The SQL behind `GET /v1/notams` and `watch list`.
enum NotamQuery {
    struct Scope: Sendable {
        var locations: [String]
        var firs: [String]
    }

    struct Row {
        var notam: Notam
        var status: String
        var removal: NotamRemoval { NotamRemoval(id: notam.id, location: notam.location) }

        func inEffect(_ now: Date) -> Bool {
            status == "active" && (notam.isEstimatedEnd || (notam.validTo.map { $0 > now } ?? true))
        }
    }

    static let columns: SQLQueryString = """
        p.raw, p.fetched_at, p.source_id, p.status, p.location_icao, n.series, n.number, n.year, n.type, n.ref_series,
        n.ref_number, n.ref_year, n.q_code, n.valid_from, n.valid_to, n.is_permanent, n.is_estimated_end, n.schedule,
        n.published_at, n.affected_fir, n.q_traffic, n.q_purpose, n.q_scope, n.q_lower_fl, n.q_upper_fl, n.q_lat,
        n.q_lon, n.q_radius_nm, n.lower_limit, n.upper_limit
        """

    /// The provider sometimes holds one NOTAM twice under two ids: one per number and location is served, the most
    /// recently stored (rows come ordered by product id within a number).
    static func unique(_ notams: [Notam]) -> [Notam] {
        var last: [String: Int] = [:]
        for (i, n) in notams.enumerated() { last["\(n.location)|\(n.designator ?? "")|\(n.action)"] = i }
        return notams.enumerated().filter { last["\($0.element.location)|\($0.element.designator ?? "")|\($0.element.action)"] == $0.offset }
            .map(\.element)
    }

    static let order: SQLQueryString = "ORDER BY p.location_icao, n.series, n.year, n.number, p.id"

    /// Item A in the lists, or (for FIRs) the Q-line FIR with an en-route or warning scope.
    static func matches(_ s: Scope) -> SQLQueryString {
        let all = s.locations + s.firs
        var clause: SQLQueryString = "(p.location_icao IN (\(binds: all))"
        if !s.firs.isEmpty {
            clause = clause + " OR (n.affected_fir IN (\(binds: s.firs)) AND (n.q_scope LIKE '%E%' OR n.q_scope LIKE '%W%'))"
        }
        return clause + ")"
    }

    /// In force: no end, an end to come, or an estimated end (EST), which only a NOTAMR or NOTAMC closes.
    static func inForce(_ now: Date) -> SQLQueryString {
        "(p.valid_to IS NULL OR p.valid_to > \(bind: now) OR n.is_estimated_end = 1)"
    }

    /// NOTAMN and NOTAMR in effect now or later.
    static func current(_ s: Scope, on sql: any SQLDatabase, now: Date) async throws -> [Row] {
        try await sql.raw("""
            SELECT \(columns) FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND p.status = 'active' AND n.type <> 'C'
              AND \(inForce(now)) AND \(matches(s))
            \(order)
            """).all().map(row)
    }

    static func count(_ s: Scope, on sql: any SQLDatabase, now: Date) async throws -> Int {
        try await sql.raw("""
            SELECT COUNT(*) AS n FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND p.status = 'active' AND n.type <> 'C'
              AND \(inForce(now)) AND \(matches(s))
            """).all().first?.decode(column: "n", as: Int.self) ?? 0
    }

    /// Every NOTAM whose change number is in (after, upTo], whatever its status.
    static func changes(_ s: Scope, after: UInt64, upTo: UInt64, on sql: any SQLDatabase) async throws -> [Row] {
        try await sql.raw("""
            SELECT \(columns) FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND p.change_seq > \(bind: after) AND p.change_seq <= \(bind: upTo)
              AND \(matches(s))
            \(order)
            """).all().map(row)
    }

    static func changeSeq(_ sql: any SQLDatabase) async throws -> UInt64 {
        try await sql.raw("SELECT change_seq FROM writer_state WHERE name = 'products'").all().first?
            .decode(column: "change_seq", as: UInt64.self) ?? 0
    }

    static func purgeHorizon(_ sql: any SQLDatabase) async throws -> UInt64 {
        try await sql.raw("""
            SELECT change_seq FROM worker_state WHERE name = \(bind: Housekeeping.notamPurgeHorizon)
            """).all().first?.decode(column: "change_seq", as: UInt64.self) ?? 0
    }

    static func row(_ r: any SQLRow) throws -> Row {
        func id(_ series: String?, _ number: Int?, _ year: Int?) -> NotamID? {
            guard let series, let number, let year else { return nil }
            return NotamID(series: series, number: number, year: year)
        }
        let series = try r.decode(column: "series", as: String.self)
        let number = try r.decode(column: "number", as: Int.self)
        let year = try r.decode(column: "year", as: Int.self)
        let q = NotamQ(traffic: try r.decode(column: "q_traffic", as: String?.self),
                       purpose: try r.decode(column: "q_purpose", as: String?.self),
                       scope: try r.decode(column: "q_scope", as: String?.self),
                       lowerFL: try r.decode(column: "q_lower_fl", as: Int?.self),
                       upperFL: try r.decode(column: "q_upper_fl", as: Int?.self),
                       lat: try r.decode(column: "q_lat", as: Double?.self),
                       lon: try r.decode(column: "q_lon", as: Double?.self),
                       radiusNM: try r.decode(column: "q_radius_nm", as: Int?.self))
        let action = switch try r.decode(column: "type", as: String.self) {
        case "R": "replace"
        case "C": "cancel"
        default: "new"
        }
        let notam = Notam(
            id: NotamID(series: series, number: number, year: year),
            location: try r.decode(column: "location_icao", as: String.self),
            action: action,
            references: id(try r.decode(column: "ref_series", as: String?.self),
                           try r.decode(column: "ref_number", as: Int?.self),
                           try r.decode(column: "ref_year", as: Int?.self)),
            qCode: try r.decode(column: "q_code", as: String?.self),
            validFrom: try r.decode(column: "valid_from", as: Date.self),
            validTo: try r.decode(column: "valid_to", as: Date?.self),
            isPermanent: try r.decode(column: "is_permanent", as: Bool.self),
            isEstimatedEnd: try r.decode(column: "is_estimated_end", as: Bool.self),
            schedule: try r.decode(column: "schedule", as: String?.self),
            publishedAt: try r.decode(column: "published_at", as: Date.self),
            raw: try r.decode(column: "raw", as: String.self),
            source: SourceInfo(provider: SourceID.provider(try r.decode(column: "source_id", as: UInt16.self)),
                               fetchedAt: try r.decode(column: "fetched_at", as: Date.self)),
            designator: NotamDesignator(series: series, number: number, year: year).designator,
            fir: try r.decode(column: "affected_fir", as: String?.self),
            q: q == NotamQ() ? nil : q,
            lowerLimit: try r.decode(column: "lower_limit", as: String?.self),
            upperLimit: try r.decode(column: "upper_limit", as: String?.self))
        return Row(notam: notam, status: try r.decode(column: "status", as: String.self))
    }
}

extension NotamsResponse: Content {}
