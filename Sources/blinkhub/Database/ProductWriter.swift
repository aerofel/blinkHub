import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit

/// One item to store in `product` (plan §5.4), with its typed extension row.
struct ProductInput: Sendable {
    var kind: String
    var sourceID: UInt16
    var naturalKey: String
    var locationICAO: String?
    var raw: String
    var issuedAt: Date?
    var validFrom: Date?
    var validTo: Date?
    var isTest = false
    /// JSON text.
    var attrs = "{}"
    /// GeoJSON geometry as JSON text, `[lon, lat]`.
    var geometry: String? = nil
    var bbox: BoundingBox? = nil
    var fetchedAt: Date
    var typed: TypedRow? = nil
    /// The upstream structured item (`product_payload`), written with the product when it is new or changed.
    var payload: Payload? = nil

    var rawSHA256: Data { Data(SHA256.hash(data: Data(raw.utf8))) }
}

struct Payload: Sendable {
    /// `geojson`, `json`, `iwxxm` or `aixm-5.1`.
    var format: String
    var body: String
}

/// What happened to one input.
enum UpsertOutcome: Sendable, Equatable {
    case inserted(id: UInt64, seq: UInt64)
    case changed(id: UInt64, seq: UInt64)
    case unchanged(id: UInt64)

    var productID: UInt64 {
        switch self {
        case .inserted(let id, _), .changed(let id, _), .unchanged(let id): id
        }
    }

    var isNewOrChanged: Bool {
        if case .unchanged = self { false } else { true }
    }
}

struct WriteStats: Sendable, Equatable {
    var seen = 0
    var new = 0
    var changed = 0
    var ended = 0
}

/// The single writer of products (plan §5.6). Every write runs in one transaction that first locks the one row of
/// `writer_state` with `SELECT … FOR UPDATE`: product writers are strictly serial, change numbers are handed out in
/// commit order without gaps, and a failed transaction leaves the counter untouched.
struct ProductWriter: Sendable {
    let database: any Database
    let now: @Sendable () -> Date

    enum Failure: Error { case noWriterState, noInsertID }

    func write<T: Sendable>(runID: UInt64? = nil,
                            _ body: @escaping @Sendable (inout WriteContext) async throws -> T) async throws -> T {
        let now = self.now()
        return try await database.transaction { db in
            let sql = db as! any SQLDatabase
            guard let row = try await sql.raw("SELECT change_seq FROM writer_state WHERE name = 'products' FOR UPDATE")
                .all().first
            else { throw Failure.noWriterState }
            let start = try row.decode(column: "change_seq", as: UInt64.self)
            var context = WriteContext(sql: sql, now: now, runID: runID, changeSeq: start)
            let result = try await body(&context)
            if context.changeSeq != start {
                try await sql.raw("""
                    UPDATE writer_state SET change_seq = \(bind: context.changeSeq), updated_at = \(bind: now)
                    WHERE name = 'products'
                    """).run()
            }
            return result
        }
    }
}

/// The state of one writer transaction.
struct WriteContext {
    let sql: any SQLDatabase
    let now: Date
    let runID: UInt64?
    private(set) var changeSeq: UInt64
    var stats = WriteStats()

    init(sql: any SQLDatabase, now: Date, runID: UInt64?, changeSeq: UInt64) {
        self.sql = sql
        self.now = now
        self.runID = runID
        self.changeSeq = changeSeq
    }

    mutating func nextSeq() -> UInt64 {
        changeSeq += 1
        return changeSeq
    }

    /// Inserts or updates products by `(kind, source_id, natural_key)`. An unchanged `raw_sha256` only updates
    /// `last_seen_at`; new or changed text gets a new `change_seq`. Typed rows follow their product.
    mutating func upsert(_ inputs: [ProductInput]) async throws -> [UpsertOutcome] {
        stats.seen += inputs.count
        var existing: [String: (id: UInt64, sha: Data)] = [:]
        let groups = Dictionary(grouping: inputs) { "\($0.kind)|\($0.sourceID)" }
        for group in groups.values {
            let kind = group[0].kind, source = group[0].sourceID
            for chunk in group.map(\.naturalKey).chunked(500) {
                let rows = try await sql.select()
                    .columns("id", "natural_key", "raw_sha256")
                    .from("product")
                    .where("kind", .equal, kind)
                    .where("source_id", .equal, source)
                    .where("natural_key", .in, chunk)
                    .all()
                for row in rows {
                    let key = try row.decode(column: "natural_key", as: String.self)
                    existing["\(kind)|\(source)|\(key)"] = (try row.decode(column: "id", as: UInt64.self),
                                                            try row.decode(column: "raw_sha256", as: Binary.self).data)
                }
            }
        }

        var outcomes: [UpsertOutcome] = []
        var unchanged: [UInt64] = []
        for input in inputs {
            let sha = input.rawSHA256
            if let found = existing["\(input.kind)|\(input.sourceID)|\(input.naturalKey)"] {
                if found.sha == sha {
                    unchanged.append(found.id)
                    outcomes.append(.unchanged(id: found.id))
                } else {
                    let seq = nextSeq()
                    try await update(id: found.id, input, sha: sha, seq: seq)
                    if let typed = input.typed { try await write(typed, productID: found.id) }
                    if let payload = input.payload { try await write(payload, productID: found.id) }
                    stats.changed += 1
                    outcomes.append(.changed(id: found.id, seq: seq))
                }
            } else {
                let seq = nextSeq()
                let id = try await insert(input, sha: sha, seq: seq)
                if let typed = input.typed { try await write(typed, productID: id) }
                if let payload = input.payload { try await write(payload, productID: id) }
                existing["\(input.kind)|\(input.sourceID)|\(input.naturalKey)"] = (id, sha)
                stats.new += 1
                outcomes.append(.inserted(id: id, seq: seq))
            }
        }
        for chunk in unchanged.chunked(500) {
            try await sql.update("product")
                .set("last_seen_at", to: now)
                .set("last_run_id", to: runID)
                .where("id", .in, chunk)
                .run()
        }
        return outcomes
    }

    /// Ends active products (`superseded`, `cancelled` or `expired`); each one gets a new `change_seq`. Products that
    /// are not active are left alone. Returns the ids that changed.
    @discardableResult
    mutating func end(_ ids: [UInt64], status: String, at endedAt: Date, supersededBy: UInt64? = nil) async throws
        -> [UInt64] {
        guard !ids.isEmpty else { return [] }
        var active: [UInt64] = []
        for chunk in ids.chunked(500) {
            let rows = try await sql.select().column("id").from("product")
                .where("id", .in, chunk).where("status", .equal, "active").orderBy("id").all()
            active += try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        }
        for id in active {
            let seq = nextSeq()
            try await sql.raw("""
                UPDATE product SET status = \(bind: status), ended_at = \(bind: endedAt),
                  superseded_by = \(bind: supersededBy), change_seq = \(bind: seq)
                WHERE id = \(bind: id)
                """).run()
        }
        stats.ended += active.count
        return active
    }

    /// Makes products with status `from` active again; each gets a new `change_seq`. Returns the ids that changed.
    @discardableResult
    mutating func reactivate(_ ids: [UInt64], from status: String) async throws -> [UInt64] {
        guard !ids.isEmpty else { return [] }
        var found: [UInt64] = []
        for chunk in ids.chunked(500) {
            let rows = try await sql.select().column("id").from("product")
                .where("id", .in, chunk).where("status", .equal, status).orderBy("id").all()
            found += try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        }
        for id in found {
            let seq = nextSeq()
            try await sql.raw("""
                UPDATE product SET status = 'active', ended_at = NULL, superseded_by = NULL, change_seq = \(bind: seq)
                WHERE id = \(bind: id)
                """).run()
        }
        stats.changed += found.count
        return found
    }

    /// Keeps one active product per location for a kind: the latest by `issued_at` (then by id). The others become
    /// `superseded` by it. Used for METAR and TAF, where a new issue replaces the previous one.
    mutating func keepLatestActive(kind: String, sourceID: UInt16, locations: Set<String>) async throws {
        for chunk in Array(locations).sorted().chunked(500) {
            let rows = try await sql.select().columns("id", "location_icao").from("product")
                .where("kind", .equal, kind).where("source_id", .equal, sourceID)
                .where("status", .equal, "active").where("location_icao", .in, chunk)
                .orderBy("location_icao").orderBy("issued_at", .descending).orderBy("id", .descending)
                .all()
            var latest: [String: UInt64] = [:]
            var older: [(UInt64, UInt64)] = []
            for row in rows {
                let id = try row.decode(column: "id", as: UInt64.self)
                let location = try row.decode(column: "location_icao", as: String.self)
                if let keep = latest[location] { older.append((id, keep)) } else { latest[location] = id }
            }
            for (id, keep) in older {
                try await end([id], status: "superseded", at: now, supersededBy: keep)
            }
        }
    }

    // MARK: - Statements

    private func insert(_ p: ProductInput, sha: Data, seq: UInt64) async throws -> UInt64 {
        try await sql.raw("""
            INSERT INTO product (kind, source_id, natural_key, location_icao, raw, raw_sha256, issued_at, valid_from,
              valid_to, status, is_test, attrs, geometry, bbox_min_lat, bbox_max_lat, bbox_min_lon, bbox_max_lon,
              bbox_wraps, first_run_id, last_run_id, fetched_at, last_seen_at, change_seq)
            VALUES (\(bind: p.kind), \(bind: p.sourceID), \(bind: p.naturalKey), \(bind: p.locationICAO),
              \(bind: p.raw), \(bind: Binary(sha)), \(bind: p.issuedAt), \(bind: p.validFrom), \(bind: p.validTo),
              'active', \(bind: p.isTest), \(bind: p.attrs), \(bind: p.geometry), \(bind: p.bbox?.minLat),
              \(bind: p.bbox?.maxLat), \(bind: p.bbox?.minLon), \(bind: p.bbox?.maxLon), \(bind: p.bbox?.wraps ?? false),
              \(bind: runID), \(bind: runID), \(bind: p.fetchedAt), \(bind: now), \(bind: seq))
            """).run()
        return try await sql.lastInsertID()
    }

    private func update(id: UInt64, _ p: ProductInput, sha: Data, seq: UInt64) async throws {
        try await sql.raw("""
            UPDATE product SET location_icao = \(bind: p.locationICAO), raw = \(bind: p.raw),
              raw_sha256 = \(bind: Binary(sha)), issued_at = \(bind: p.issuedAt), valid_from = \(bind: p.validFrom),
              valid_to = \(bind: p.validTo), is_test = \(bind: p.isTest), attrs = \(bind: p.attrs),
              geometry = \(bind: p.geometry), bbox_min_lat = \(bind: p.bbox?.minLat),
              bbox_max_lat = \(bind: p.bbox?.maxLat), bbox_min_lon = \(bind: p.bbox?.minLon),
              bbox_max_lon = \(bind: p.bbox?.maxLon), bbox_wraps = \(bind: p.bbox?.wraps ?? false),
              last_run_id = \(bind: runID), fetched_at = \(bind: p.fetchedAt), last_seen_at = \(bind: now),
              change_seq = \(bind: seq)
            WHERE id = \(bind: id)
            """).run()
    }

    private func write(_ payload: Payload, productID id: UInt64) async throws {
        try await sql.raw("""
            INSERT INTO product_payload (product_id, format, body) VALUES (\(bind: id), \(bind: payload.format),
              \(bind: payload.body))
            ON DUPLICATE KEY UPDATE body = VALUES(body)
            """).run()
    }

    private func write(_ typed: TypedRow, productID id: UInt64) async throws {
        switch typed {
        case .metar(let m):
            try await sql.raw("""
                INSERT INTO metar (product_id, station, observed_at, report_type, is_corrected, is_auto, visibility_m,
                  ceiling_ft, wind_dir_deg, wind_kt, gust_kt, temp_c, dewpoint_c, qnh_hpa)
                VALUES (\(bind: id), \(bind: m.station), \(bind: m.observedAt), \(bind: m.reportType),
                  \(bind: m.isCorrected), \(bind: m.isAuto), \(bind: m.visibilityM), \(bind: m.ceilingFt),
                  \(bind: m.windDirDeg), \(bind: m.windKt), \(bind: m.gustKt), \(bind: m.tempC), \(bind: m.dewpointC),
                  \(bind: m.qnhHPa))
                ON DUPLICATE KEY UPDATE station = VALUES(station), observed_at = VALUES(observed_at),
                  report_type = VALUES(report_type), is_corrected = VALUES(is_corrected), is_auto = VALUES(is_auto),
                  visibility_m = VALUES(visibility_m), ceiling_ft = VALUES(ceiling_ft),
                  wind_dir_deg = VALUES(wind_dir_deg), wind_kt = VALUES(wind_kt), gust_kt = VALUES(gust_kt),
                  temp_c = VALUES(temp_c), dewpoint_c = VALUES(dewpoint_c), qnh_hpa = VALUES(qnh_hpa)
                """).run()
        case .taf(let t):
            try await sql.raw("""
                INSERT INTO taf (product_id, station, issued_at, valid_from, valid_to, is_amended, is_corrected,
                  is_cancelled, min_visibility_m, min_ceiling_ft)
                VALUES (\(bind: id), \(bind: t.station), \(bind: t.issuedAt), \(bind: t.validFrom), \(bind: t.validTo),
                  \(bind: t.isAmended), \(bind: t.isCorrected), \(bind: t.isCancelled), \(bind: t.minVisibilityM),
                  \(bind: t.minCeilingFt))
                ON DUPLICATE KEY UPDATE station = VALUES(station), issued_at = VALUES(issued_at),
                  valid_from = VALUES(valid_from), valid_to = VALUES(valid_to), is_amended = VALUES(is_amended),
                  is_corrected = VALUES(is_corrected), is_cancelled = VALUES(is_cancelled),
                  min_visibility_m = VALUES(min_visibility_m), min_ceiling_ft = VALUES(min_ceiling_ft)
                """).run()
        case .sigmet(let s):
            try await sql.raw("""
                INSERT INTO sigmet (product_id, wire_id, class, fir, fir_name, issuer, series, area_index, hazard,
                  qualifier, observed, base_fl, top_fl, move_dir, move_kt, intensity, valid_from, valid_to, undrawn,
                  cancels_series)
                VALUES (\(bind: id), \(bind: s.wireID), 'sigmet', \(bind: s.fir), \(bind: s.firName), \(bind: s.issuer),
                  \(bind: s.series), \(bind: s.areaIndex), \(bind: s.hazard), \(bind: s.qualifier), \(bind: s.observed),
                  \(bind: s.baseFL), \(bind: s.topFL), \(bind: s.moveDir), \(bind: s.moveKt), \(bind: s.intensity),
                  \(bind: s.validFrom), \(bind: s.validTo), \(bind: s.undrawn), \(bind: s.cancelsSeries))
                ON DUPLICATE KEY UPDATE fir_name = VALUES(fir_name), issuer = VALUES(issuer),
                  hazard = VALUES(hazard), qualifier = VALUES(qualifier), observed = VALUES(observed),
                  base_fl = VALUES(base_fl), top_fl = VALUES(top_fl), move_dir = VALUES(move_dir),
                  move_kt = VALUES(move_kt), intensity = VALUES(intensity), valid_from = VALUES(valid_from),
                  valid_to = VALUES(valid_to), undrawn = VALUES(undrawn), cancels_series = VALUES(cancels_series)
                """).run()
        case .advisory(let a):
            try await sql.raw("""
                INSERT INTO advisory (product_id, wire_id, type, centre, issuer, wmo_header, subject, advisory_number,
                  issued_at, next_at, is_final, position_lat, position_lon)
                VALUES (\(bind: id), \(bind: a.wireID), \(bind: a.type), \(bind: a.centre), \(bind: a.issuer),
                  \(bind: a.header), \(bind: a.subject), \(bind: a.advisoryNumber), \(bind: a.issuedAt), \(bind: a.nextAt),
                  \(bind: a.isFinal), \(bind: a.positionLat), \(bind: a.positionLon))
                ON DUPLICATE KEY UPDATE centre = VALUES(centre), subject = VALUES(subject),
                  advisory_number = VALUES(advisory_number), issued_at = VALUES(issued_at), next_at = VALUES(next_at),
                  is_final = VALUES(is_final), position_lat = VALUES(position_lat), position_lon = VALUES(position_lon)
                """).run()
        case .notam(let n):
            try await sql.raw("""
                INSERT INTO notam (product_id, upstream_id, classification, account_id, series, number, year, type,
                  ref_series, ref_number, ref_year, location, affected_fir, q_code, q_traffic, q_purpose, q_scope,
                  q_lower_fl, q_upper_fl, q_lat, q_lon, q_radius_nm, valid_from, valid_to, is_permanent,
                  is_estimated_end, schedule, lower_limit, upper_limit, text_e, published_at, upstream_updated)
                VALUES (\(bind: id), \(bind: n.upstreamID), \(bind: n.classification), \(bind: n.accountID),
                  \(bind: n.series), \(bind: n.number), \(bind: n.year), \(bind: n.type), \(bind: n.refSeries),
                  \(bind: n.refNumber), \(bind: n.refYear), \(bind: n.location), \(bind: n.affectedFIR), \(bind: n.qCode),
                  \(bind: n.qTraffic), \(bind: n.qPurpose), \(bind: n.qScope), \(bind: n.qLowerFL), \(bind: n.qUpperFL),
                  \(bind: n.qLat), \(bind: n.qLon), \(bind: n.qRadiusNM), \(bind: n.validFrom), \(bind: n.validTo),
                  \(bind: n.isPermanent), \(bind: n.isEstimatedEnd), \(bind: n.schedule), \(bind: n.lowerLimit),
                  \(bind: n.upperLimit), \(bind: n.textE), \(bind: n.publishedAt), \(bind: n.upstreamUpdated))
                ON DUPLICATE KEY UPDATE upstream_id = VALUES(upstream_id), account_id = VALUES(account_id),
                  series = VALUES(series), number = VALUES(number), year = VALUES(year), type = VALUES(type),
                  ref_series = VALUES(ref_series), ref_number = VALUES(ref_number), ref_year = VALUES(ref_year),
                  location = VALUES(location), affected_fir = VALUES(affected_fir), q_code = VALUES(q_code),
                  q_traffic = VALUES(q_traffic), q_purpose = VALUES(q_purpose), q_scope = VALUES(q_scope),
                  q_lower_fl = VALUES(q_lower_fl), q_upper_fl = VALUES(q_upper_fl), q_lat = VALUES(q_lat),
                  q_lon = VALUES(q_lon), q_radius_nm = VALUES(q_radius_nm), valid_from = VALUES(valid_from),
                  valid_to = VALUES(valid_to), is_permanent = VALUES(is_permanent),
                  is_estimated_end = VALUES(is_estimated_end), schedule = VALUES(schedule),
                  lower_limit = VALUES(lower_limit), upper_limit = VALUES(upper_limit), text_e = VALUES(text_e),
                  published_at = VALUES(published_at), upstream_updated = VALUES(upstream_updated)
                """).run()
        }
    }
}

/// The typed extension of a product.
enum TypedRow: Sendable {
    case metar(MetarRow)
    case taf(TafRow)
    case sigmet(SigmetRow)
    case notam(NotamRow)
    case advisory(AdvisoryRow)
}

struct AdvisoryRow: Sendable {
    var wireID: String
    var type: String
    var centre: String
    var issuer: String
    var header: String
    var subject: String
    var advisoryNumber: String?
    var issuedAt: Date
    var nextAt: Date?
    var isFinal: Bool
    var positionLat: Double?
    var positionLon: Double?
}

struct NotamRow: Sendable {
    var upstreamID: String
    var classification: String
    var accountID: String?
    var series: String
    var number: Int
    var year: Int
    var type: String
    var refSeries: String?
    var refNumber: Int?
    var refYear: Int?
    var location: String
    var affectedFIR: String?
    var qCode: String?
    var qTraffic: String?
    var qPurpose: String?
    var qScope: String?
    var qLowerFL: Int?
    var qUpperFL: Int?
    var qLat: Double?
    var qLon: Double?
    var qRadiusNM: Int?
    var validFrom: Date
    var validTo: Date?
    var isPermanent: Bool
    var isEstimatedEnd: Bool
    var schedule: String?
    var lowerLimit: String?
    var upperLimit: String?
    var textE: String?
    var publishedAt: Date
    var upstreamUpdated: Date?
}

struct MetarRow: Sendable {
    var station: String
    var observedAt: Date
    var reportType: String
    var isCorrected: Bool
    var isAuto: Bool?
    var visibilityM: Int?
    var ceilingFt: Int?
    var windDirDeg: Int?
    var windKt: Int?
    var gustKt: Int?
    var tempC: Double?
    var dewpointC: Double?
    var qnhHPa: Double?
}

struct TafRow: Sendable {
    var station: String
    var issuedAt: Date
    var validFrom: Date
    var validTo: Date
    var isAmended: Bool
    var isCorrected: Bool
    var isCancelled: Bool
    var minVisibilityM: Int?
    var minCeilingFt: Int?
}

struct SigmetRow: Sendable {
    var wireID: String
    var fir: String
    var firName: String?
    var issuer: String?
    var series: String
    var areaIndex: Int
    var hazard: String?
    var qualifier: String?
    var observed: Bool?
    var baseFL: Int?
    var topFL: Int?
    var moveDir: String?
    var moveKt: Int?
    var intensity: String?
    var validFrom: Date
    var validTo: Date
    var undrawn: String?
    var cancelsSeries: String?
}

extension SQLDatabase {
    /// The id of the row the last `INSERT` on this connection created. Only meaningful inside a transaction (one
    /// connection); `INSERT … RETURNING` is not used because mysql-nio's prepared statements do not support it.
    func lastInsertID() async throws -> UInt64 {
        guard let row = try await raw("SELECT LAST_INSERT_ID() AS id").all().first else {
            throw ProductWriter.Failure.noInsertID
        }
        return try row.decode(column: "id", as: UInt64.self)
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0 ..< Swift.min($0 + size, count)]) }
    }
}
