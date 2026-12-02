import BlinkHubCore
import Foundation
import SQLKit

/// A product read back as its wire object, with what matching and significance need (plan §19 task 5).
struct StoredItem: Sendable {
    var productID: UInt64
    var changeSeq: UInt64
    var status: String
    var item: EventItem
    /// NOTAM: the provider's polygons.
    var polygons: [GeoPolygon] = []
    /// METAR: ceiling and visibility; TAF: the worst over its validity.
    var weather: WeatherValues? = nil
    /// NOTAM item E (closure detection).
    var textE: String? = nil
    /// A SIGMET cancellation bulletin (not a hazard).
    var isCancelBulletin = false

    var isActive: Bool { status == "active" }
}

extension EventItem {
    /// The event kind: `metar`, `taf`, `notam`, `sigmet` or `advisory`.
    var kind: String {
        switch self {
        case .metar: "metar"
        case .taf: "taf"
        case .notam: "notam"
        case .sigmet: "sigmet"
        case .advisory: "advisory"
        }
    }

    /// `icao` of an event: the station or NOTAM item A; nil for SIGMETs and advisories (contract §6).
    var icao: String? {
        switch self {
        case .metar(let m): m.station
        case .taf(let t): t.station
        case .notam(let n): n.location
        case .sigmet, .advisory: nil
        }
    }

    /// The item's own identity: station, NOTAM designator, SIGMET or advisory id.
    var ref: String {
        switch self {
        case .metar(let m): m.station
        case .taf(let t): t.station
        case .notam(let n): NotamDesignator(series: n.id.series, number: n.id.number, year: n.id.year).designator
        case .sigmet(let s): s.id
        case .advisory(let a): a.id
        }
    }

    var issuedAt: Date? {
        switch self {
        case .metar(let m): m.observedAt
        case .taf(let t): t.issuedAt
        case .notam(let n): n.publishedAt
        case .sigmet(let s): s.validFrom
        case .advisory(let a): a.issuedAt
        }
    }

    /// The identity a subscription holds: kind, icao and ref.
    var identity: String { "\(kind)|\(icao ?? "")|\(ref)" }
}

extension SubscriptionScope {
    func matches(_ s: StoredItem) -> Bool {
        switch s.item {
        case .metar(let m): matches(station: m.station, kind: "metar")
        case .taf(let t): matches(station: t.station, kind: "taf")
        case .notam(let n): matches(notam: n, polygons: s.polygons)
        case .sigmet(let x): !s.isCancelBulletin && matches(sigmet: x)
        case .advisory(let a): matches(advisory: a)
        }
    }
}

/// Reads products as `StoredItem`s for a condition on `p` (product) and the typed table.
enum StoredItems {
    // MARK: Conditions

    /// Products whose change number is in (after, upTo], except expiries (expiry is not an event). NOTAMs, METARs and
    /// TAFs only for the given indicators.
    static func changed(after: UInt64, upTo: UInt64, airports: [String], notamScope: NotamQuery.Scope,
                        on sql: any SQLDatabase) async throws -> [StoredItem] {
        let range: SQLQueryString = "p.change_seq > \(bind: after) AND p.change_seq <= \(bind: upTo) AND p.status <> 'expired'"
        var items: [StoredItem] = []
        if !airports.isEmpty {
            items += try await metars(range + " AND p.location_icao IN (\(binds: airports))", on: sql)
            items += try await tafs(range + " AND t.station IN (\(binds: airports))", on: sql)
        }
        if !(notamScope.locations + notamScope.firs).isEmpty {
            items += try await notams(range + " AND " + NotamQuery.matches(notamScope), on: sql)
        }
        items += try await sigmets(range, on: sql)
        items += try await advisories(range, on: sql)
        return items.sorted { $0.changeSeq < $1.changeSeq }
    }

    /// The products with these ids, whatever their kind.
    static func byID(_ ids: [UInt64], on sql: any SQLDatabase) async throws -> [UInt64: StoredItem] {
        var out: [UInt64: StoredItem] = [:]
        for chunk in Array(Set(ids)).sorted().chunked(500) {
            let cond: SQLQueryString = "p.id IN (\(binds: chunk))"
            for item in try await metars(cond, on: sql) + tafs(cond, on: sql) + notams(cond, on: sql)
                + sigmets(cond, on: sql) + advisories(cond, on: sql) {
                out[item.productID] = item
            }
        }
        return out
    }

    // MARK: Loaders

    static func metars(_ cond: SQLQueryString, on sql: any SQLDatabase) async throws -> [StoredItem] {
        try await sql.raw("""
            SELECT p.id, p.change_seq, p.status, p.raw, p.fetched_at, p.source_id, m.station, m.observed_at,
                   m.is_corrected, m.visibility_m, m.ceiling_ft
            FROM product p JOIN metar m ON m.product_id = p.id
            WHERE p.kind = 'metar' AND \(cond)
            ORDER BY m.station, m.observed_at, p.id
            """).all().map { r in
            let metar = Metar(station: try r.decode(column: "station", as: String.self),
                              raw: try r.decode(column: "raw", as: String.self),
                              observedAt: try r.decode(column: "observed_at", as: Date.self),
                              isCorrected: try r.decode(column: "is_corrected", as: Bool.self),
                              source: try source(r))
            return StoredItem(productID: try r.decode(column: "id", as: UInt64.self),
                              changeSeq: try r.decode(column: "change_seq", as: UInt64.self),
                              status: try r.decode(column: "status", as: String.self), item: .metar(metar),
                              weather: WeatherValues(ceilingFt: try r.decode(column: "ceiling_ft", as: Int?.self),
                                                     visibilityM: try r.decode(column: "visibility_m", as: Int?.self)))
        }
    }

    static func tafs(_ cond: SQLQueryString, on sql: any SQLDatabase) async throws -> [StoredItem] {
        try await sql.raw("""
            SELECT p.id, p.change_seq, p.status, p.raw, p.fetched_at, p.source_id, t.station, t.issued_at,
                   t.valid_from, t.valid_to, t.is_amended, t.is_corrected, t.is_cancelled, t.min_visibility_m,
                   t.min_ceiling_ft
            FROM product p JOIN taf t ON t.product_id = p.id
            WHERE p.kind = 'taf' AND \(cond)
            ORDER BY t.station, t.issued_at, p.id
            """).all().map { r in
            let taf = Taf(station: try r.decode(column: "station", as: String.self),
                          raw: try r.decode(column: "raw", as: String.self),
                          issuedAt: try r.decode(column: "issued_at", as: Date.self),
                          validFrom: try r.decode(column: "valid_from", as: Date.self),
                          validTo: try r.decode(column: "valid_to", as: Date.self),
                          isAmended: try r.decode(column: "is_amended", as: Bool.self),
                          isCorrected: try r.decode(column: "is_corrected", as: Bool.self),
                          isCancelled: try r.decode(column: "is_cancelled", as: Bool.self),
                          source: try source(r))
            return StoredItem(productID: try r.decode(column: "id", as: UInt64.self),
                              changeSeq: try r.decode(column: "change_seq", as: UInt64.self),
                              status: try r.decode(column: "status", as: String.self), item: .taf(taf),
                              weather: WeatherValues(ceilingFt: try r.decode(column: "min_ceiling_ft", as: Int?.self),
                                                     visibilityM: try r.decode(column: "min_visibility_m", as: Int?.self)))
        }
    }

    static func notams(_ cond: SQLQueryString, on sql: any SQLDatabase) async throws -> [StoredItem] {
        try await sql.raw("""
            SELECT \(NotamQuery.columns), p.id, p.change_seq, p.geometry, n.text_e
            FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND \(cond)
            \(NotamQuery.order)
            """).all().map { r in
            let row = try NotamQuery.row(r)
            return StoredItem(productID: try r.decode(column: "id", as: UInt64.self),
                              changeSeq: try r.decode(column: "change_seq", as: UInt64.self),
                              status: row.status, item: .notam(row.notam),
                              polygons: polygons(try r.decode(column: "geometry", as: String?.self)),
                              textE: try r.decode(column: "text_e", as: String?.self))
        }
    }

    static func sigmets(_ cond: SQLQueryString, on sql: any SQLDatabase) async throws -> [StoredItem] {
        try await sql.raw("""
            SELECT \(SigmetController.columns), p.id, p.change_seq, p.status, s.cancels_series
            FROM product p JOIN sigmet s ON s.product_id = p.id
            WHERE p.kind = 'sigmet' AND \(cond)
            ORDER BY s.fir, s.wire_id
            """).all().map { r in
            StoredItem(productID: try r.decode(column: "id", as: UInt64.self),
                       changeSeq: try r.decode(column: "change_seq", as: UInt64.self),
                       status: try r.decode(column: "status", as: String.self),
                       item: .sigmet(try SigmetController.entry(r).sigmet),
                       isCancelBulletin: try r.decode(column: "cancels_series", as: String?.self) != nil)
        }
    }

    static func advisories(_ cond: SQLQueryString, on sql: any SQLDatabase) async throws -> [StoredItem] {
        try await sql.raw("""
            SELECT \(AdvisoryController.columns), p.id, p.change_seq
            FROM product p JOIN advisory a ON a.product_id = p.id
            WHERE p.kind IN ('vaa', 'tca') AND \(cond)
            \(AdvisoryController.order)
            """).all().map { r in
            let row = try AdvisoryController.row(r)
            return StoredItem(productID: try r.decode(column: "id", as: UInt64.self),
                              changeSeq: try r.decode(column: "change_seq", as: UInt64.self),
                              status: try r.decode(column: "status", as: String.self), item: .advisory(row.advisory))
        }
    }

    private static func source(_ r: any SQLRow) throws -> SourceInfo {
        SourceInfo(provider: SourceID.provider(try r.decode(column: "source_id", as: UInt16.self)),
                   fetchedAt: try r.decode(column: "fetched_at", as: Date.self))
    }

    /// The polygons of a stored GeoJSON geometry (`[lon, lat]`); none for points or unreadable text.
    static func polygons(_ json: String?) -> [GeoPolygon] {
        guard let json, json.contains("Polygon"),
              let g = try? JSONDecoder().decode(NMSGeoJSON.Geometry.self, from: Data(json.utf8))
        else { return [] }
        return g.polygonRings.map { GeoPolygon(ring: $0) }.filter { $0.ring.count >= 3 }
    }
}

/// What a subscription holds now (plan §19): the snapshot's content, before encoding.
struct HeldItems: Sendable {
    var metars: [StoredItem] = []
    var tafs: [StoredItem] = []
    var notams: [StoredItem] = []
    var sigmets: [StoredItem] = []
    var advisories: [StoredItem] = []

    var all: [StoredItem] { metars + tafs + notams + sigmets + advisories }

    /// Latest METAR per station; latest and previous TAF per station still valid; NOTAMN/NOTAMR in effect or to come
    /// (one per number and location); SIGMETs and advisories in effect. Each list in the scope.
    static func load(_ scope: SubscriptionScope, on sql: any SQLDatabase, now: Date) async throws -> HeldItems {
        var held = HeldItems()
        let airports = scope.airports
        if scope.wants("metar"), !airports.isEmpty {
            held.metars = try await StoredItems.metars("p.status = 'active' AND p.location_icao IN (\(binds: airports))",
                                                       on: sql)
        }
        if scope.wants("taf"), !airports.isEmpty {
            let rows = try await StoredItems.tafs("""
                p.status IN ('active', 'superseded') AND t.station IN (\(binds: airports)) AND t.valid_to > \(bind: now)
                """, on: sql)
            // Rows come oldest first per station: keep the last two.
            var perStation: [String: [StoredItem]] = [:]
            for row in rows { perStation[row.item.icao ?? "", default: []].append(row) }
            held.tafs = perStation.keys.sorted().flatMap { perStation[$0]!.suffix(2) }
        }
        if scope.wants("notam"), !scope.notamLocations.isEmpty {
            let rows = try await StoredItems.notams("""
                p.status = 'active' AND n.type <> 'C' AND \(NotamQuery.inForce(now))
                AND \(NotamQuery.matches(NotamQuery.Scope(locations: scope.airports, firs: scope.firs)))
                """, on: sql)
            held.notams = unique(rows.filter(scope.matches))
        }
        if scope.wants("sigmet") {
            held.sigmets = try await StoredItems.sigmets("""
                p.status = 'active' AND s.cancels_series IS NULL AND s.valid_to > \(bind: now)
                """, on: sql).filter(scope.matches)
        }
        let types = ["vaa", "tca"].filter(scope.wants)
        if !types.isEmpty {
            held.advisories = try await StoredItems.advisories("""
                p.kind IN (\(binds: types)) AND p.status = 'active' AND p.valid_to > \(bind: now)
                """, on: sql).filter(scope.matches)
        }
        return held
    }

    /// One NOTAM per number and location (the provider sometimes holds one twice): the last stored.
    static func unique(_ items: [StoredItem]) -> [StoredItem] {
        var last: [String: Int] = [:]
        for (i, s) in items.enumerated() { last[s.item.identity] = i }
        return items.enumerated().filter { last[$0.element.item.identity] == $0.offset }.map(\.element)
    }

    /// Inventory keys (plan §19): NOTAMs, SIGMETs and advisories.
    var inventoryKeys: [String] {
        notams.compactMap { if case .notam(let n) = $0.item { Inventory.key(notam: n) } else { nil } }
            + sigmets.compactMap { if case .sigmet(let s) = $0.item { Inventory.key(sigmet: s) } else { nil } }
            + advisories.compactMap { if case .advisory(let a) = $0.item { Inventory.key(advisory: a) } else { nil } }
    }
}
