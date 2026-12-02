import BlinkHubCore
import Foundation
import SQLKit

/// Applies provider NOTAM records to the product tables (plan §16 task 7). Used by the NOTAM feed and by
/// `blinkhub notam import`.
struct NotamIngest: Sendable {
    var classification = "INTERNATIONAL"
    var writer: ProductWriter
    var runID: UInt64?
    var now: @Sendable () -> Date

    static let chunk = 1000

    /// Upserts the records in effect, ends the NOTAMs that a NOTAMR or NOTAMC names, and ends those the provider
    /// reports cancelled or that are past their end. Records past their end are not stored.
    func apply(_ records: [NMSNotamRecord], fetchedAt: Date) async throws -> WriteStats {
        var total = WriteStats()
        // NOTAMN first, so that a NOTAMR or NOTAMC finds its reference even when it lands in a later chunk.
        let ordered = records.filter { $0.reference == nil } + records.filter { $0.reference != nil }
        for chunk in ordered.chunked(Self.chunk) {
            let classification = self.classification
            let stats = try await writer.write(runID: runID) { w in
                let now = w.now
                let live = chunk.filter { Self.inEffect($0, now: now) }
                let ended = chunk.filter { !Self.inEffect($0, now: now) }
                let outcomes = try await w.upsert(live.map {
                    Self.input($0, classification: classification, fetchedAt: fetchedAt)
                })
                for (record, outcome) in zip(live, outcomes) where record.reference != nil && outcome.isNewOrChanged {
                    try await Self.applyReference(of: record, productID: outcome.productID, in: &w)
                }
                // EST NOTAMs expired by the former rule come back while the provider still holds them.
                let estimated = zip(live, outcomes).filter { $0.0.isEstimatedEnd }.map { $0.1.productID }
                try await w.reactivate(estimated, from: "expired")
                for record in ended {
                    try await Self.end(record, in: &w)
                }
                return w.stats
            }
            total.seen += stats.seen
            total.new += stats.new
            total.changed += stats.changed
            total.ended += stats.ended
        }
        return total
    }

    /// After a full load: ends the active NOTAMs absent from the file, unless they were updated after the file was
    /// built (a delta may have brought them). Returns how many.
    func reconcile(seen: Set<String>, fileTime: Date) async throws -> Int {
        let sql = writer.database as! any SQLDatabase
        let rows = try await sql.raw("""
            SELECT p.id, p.natural_key, n.upstream_updated FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND p.source_id = \(bind: SourceID.faaNMS) AND p.status = 'active'
            """).all()
        var absent: [UInt64] = []
        for row in rows {
            let key = try row.decode(column: "natural_key", as: String.self)
            let updated = try row.decode(column: "upstream_updated", as: Date?.self)
            if !seen.contains(key), updated.map({ $0 < fileTime }) ?? true {
                absent.append(try row.decode(column: "id", as: UInt64.self))
            }
        }
        var ended = 0
        for chunk in absent.chunked(Self.chunk) {
            ended += try await writer.write(runID: runID) { w in
                try await w.end(chunk, status: "cancelled", at: w.now).count
            }
        }
        return ended
    }

    static func inEffect(_ r: NMSNotamRecord, now: Date) -> Bool {
        if let c = r.cancelledAt, c <= now { return false }
        // An estimated end (EST) is not an expiry: the NOTAM stays in force until replaced or cancelled.
        if let end = r.validTo, end <= now, !r.isEstimatedEnd { return false }
        return true
    }

    /// A NOTAMR supersedes, a NOTAMC cancels, the active NOTAM with the referenced number at the same location
    /// (numbers repeat across states, so the location is part of the key).
    static func applyReference(of r: NMSNotamRecord, productID: UInt64, in w: inout WriteContext) async throws {
        guard let ref = r.reference else { return }
        let rows = try await w.sql.raw("""
            SELECT p.id FROM product p JOIN notam n ON n.product_id = p.id
            WHERE p.kind = 'notam' AND p.status = 'active' AND n.series = \(bind: ref.series)
              AND n.number = \(bind: ref.number) AND n.year = \(bind: ref.year) AND n.location = \(bind: r.location)
              AND p.id <> \(bind: productID)
            """).all()
        let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        guard !ids.isEmpty else { return }
        let ended: [UInt64]
        if r.action == .replace {
            ended = try await w.end(ids, status: "superseded", at: r.issued, supersededBy: productID)
        } else {
            ended = try await w.end(ids, status: "cancelled", at: r.issued)
            for chunk in ended.chunked(500) {
                try await w.sql.update("notam").set("cancelled_at", to: r.issued).where("product_id", .in, chunk).run()
            }
        }
        if let first = ended.first ?? ids.first {
            try await w.sql.update("notam").set("ref_product_id", to: first).where("product_id", .equal, productID)
                .run()
        }
    }

    /// A record no longer in effect: the held product, if active, ends (`cancelled` when the provider says so,
    /// `expired` otherwise).
    static func end(_ r: NMSNotamRecord, in w: inout WriteContext) async throws {
        let rows = try await w.sql.raw("""
            SELECT id FROM product
            WHERE kind = 'notam' AND source_id = \(bind: SourceID.faaNMS) AND natural_key = \(bind: r.upstreamID)
              AND status = 'active'
            """).all()
        let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        guard !ids.isEmpty else { return }
        if let at = r.cancelledAt {
            let ended = try await w.end(ids, status: "cancelled", at: at)
            for chunk in ended.chunked(500) {
                try await w.sql.update("notam").set("cancelled_at", to: at).where("product_id", .in, chunk).run()
            }
        } else {
            try await w.end(ids, status: "expired", at: r.validTo ?? w.now)
        }
    }

    static func input(_ r: NMSNotamRecord, classification: String, fetchedAt: Date) -> ProductInput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var geometry: String? = nil
        if let g = r.geometry, !g.isEmpty, let data = try? encoder.encode(g) {
            geometry = String(decoding: data, as: UTF8.self)
        } else if let lat = r.q.lat, let lon = r.q.lon,
                  let data = try? encoder.encode(NMSGeoJSON.Geometry.point([lon, lat])) {
            geometry = String(decoding: data, as: UTF8.self)
        }
        let payload = (try? encoder.encode(r.feature)).map { Payload(format: "geojson", body: String(decoding: $0, as: UTF8.self)) }
        return ProductInput(
            kind: "notam",
            sourceID: SourceID.faaNMS,
            naturalKey: r.upstreamID,
            locationICAO: r.location,
            raw: r.raw,
            issuedAt: r.issued,
            validFrom: r.validFrom,
            validTo: r.validTo,
            geometry: geometry,
            bbox: r.boundingBox,
            fetchedAt: fetchedAt,
            typed: .notam(NotamRow(
                upstreamID: r.upstreamID, classification: classification, accountID: r.accountID,
                series: r.id.series, number: r.id.number, year: r.id.year, type: r.action.rawValue,
                refSeries: r.reference?.series, refNumber: r.reference?.number, refYear: r.reference?.year,
                location: r.location, affectedFIR: r.fir, qCode: r.q.code, qTraffic: r.q.traffic,
                qPurpose: r.q.purpose, qScope: r.q.scope, qLowerFL: r.q.lowerFL, qUpperFL: r.q.upperFL,
                qLat: r.q.lat, qLon: r.q.lon, qRadiusNM: r.q.radiusNM.map { min($0, 999) },
                validFrom: r.validFrom, validTo: r.validTo, isPermanent: r.isPermanent,
                isEstimatedEnd: r.isEstimatedEnd, schedule: r.schedule.map { String($0.prefix(20_000)) },
                lowerLimit: r.lowerLimit.map { String($0.prefix(80)) },
                upperLimit: r.upperLimit.map { String($0.prefix(80)) }, textE: r.text, publishedAt: r.issued,
                upstreamUpdated: r.lastUpdated)),
            payload: payload)
    }
}

/// The NOTAM feed's own state in `feed_state` (source `faa-nms`, feed `notam`): `watermark` is the delta position;
/// `detail` holds the times of the last pull, the last full pull and the build time of the last applied full load.
struct NotamState: Sendable, Equatable {
    var watermark: Date?
    var lastPullAt: Date?
    var lastFullPullAt: Date?
    var lastFullFileAt: Date?

    static let feed = "notam"

    /// The state, creating the row on first use.
    static func read(_ sql: any SQLDatabase) async throws -> NotamState {
        try await sql.raw("""
            INSERT IGNORE INTO feed_state (source_id, feed) VALUES (\(bind: SourceID.faaNMS), \(bind: feed))
            """).run()
        return try await peek(sql)
    }

    /// The state, read only.
    static func peek(_ sql: any SQLDatabase) async throws -> NotamState {
        guard let row = try await sql.raw("""
            SELECT watermark, detail FROM feed_state WHERE source_id = \(bind: SourceID.faaNMS) AND feed = \(bind: feed)
            """).all().first
        else { return NotamState() }
        let detail = (try row.decode(column: "detail", as: String?.self))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        return NotamState(watermark: try row.decode(column: "watermark", as: Date?.self),
                          lastPullAt: detail["lastPullAt"].flatMap(ISOTime.parse),
                          lastFullPullAt: detail["lastFullPullAt"].flatMap(ISOTime.parse),
                          lastFullFileAt: detail["lastFullFileAt"].flatMap(ISOTime.parse))
    }

    /// Sets one time in `detail` (other keys untouched).
    static func set(_ key: String, _ date: Date, _ sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE feed_state SET detail = JSON_SET(COALESCE(detail, '{}'), \(bind: "$.\(key)"), \(bind: ISOTime.format(date)))
            WHERE source_id = \(bind: SourceID.faaNMS) AND feed = \(bind: feed)
            """).run()
    }

    static func setWatermark(_ date: Date, _ sql: any SQLDatabase) async throws {
        try await sql.raw("""
            UPDATE feed_state SET watermark = \(bind: date)
            WHERE source_id = \(bind: SourceID.faaNMS) AND feed = \(bind: feed)
            """).run()
    }
}

extension Gunzip {
    /// The MTIME of a gzip header (the file's build time), nil when unset.
    static func modificationTime(_ gz: Data) -> Date? {
        guard gz.count >= 10, gz[gz.startIndex] == 0x1F, gz[gz.startIndex + 1] == 0x8B else { return nil }
        let b = gz.startIndex + 4
        let t = UInt32(gz[b]) | UInt32(gz[b + 1]) << 8 | UInt32(gz[b + 2]) << 16 | UInt32(gz[b + 3]) << 24
        return t == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(t))
    }
}
