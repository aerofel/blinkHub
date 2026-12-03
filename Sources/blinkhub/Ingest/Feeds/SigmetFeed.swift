import BlinkHubCore
import Foundation
import SQLKit

/// SIGMETs of the world from the unified `sigmets.cache.json.gz`, every 2 minutes (plan §3.1). There is no separate
/// "isigmet" job: that API endpoint is deprecated and its content is part of this feed. A `CNL SIGMET` bulletin marks
/// the SIGMET it names cancelled. A SIGMET that only disappears from the file is kept until its end of validity.
struct SigmetFeed: Feed {
    let sourceID = SourceID.noaaAWC
    let name = "sigmet"
    var schedule = FeedSchedule(interval: .seconds(120))

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        guard let file = try await AWCFile.fetch("sigmets.cache.json.gz", context: context) else {
            return .notModified
        }
        let report = try AWCSigmetJSON.parse(file.data)
        let fetchedAt = context.services.now()
        let areas = report.records.flatMap(AWCSigmetJSON.areas(of:))
        let inputs = areas.map { Self.input($0, fetchedAt: fetchedAt) }
        let stats = try await context.writer.write(runID: context.runID) { w in
            _ = try await w.upsert(inputs)
            for cancel in areas where cancel.cancelsSeries != nil {
                try await Self.applyCancellation(cancel, in: &w)
            }
            try await SigmetGatewayFeed.endCovered(in: &w, at: fetchedAt)
            return w.stats
        }
        await context.services.sigmetCache.invalidate()
        return FeedOutcome(status: .ok, httpStatus: file.status, bytesIn: file.compressedBytes, stats: stats,
                           validators: file.validators,
                           note: AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) }))
    }

    /// Marks the active SIGMETs of the bulletin's FIR and the named series cancelled.
    static func applyCancellation(_ cancel: SigmetAreaRecord, in w: inout WriteContext) async throws {
        guard let series = cancel.cancelsSeries else { return }
        let rows = try await w.sql.raw("""
            SELECT p.id FROM product p JOIN sigmet s ON s.product_id = p.id
            WHERE p.kind = 'sigmet' AND p.status = 'active' AND s.fir = \(bind: cancel.sigmet.fir)
              AND s.series = \(bind: series) AND s.cancels_series IS NULL AND s.valid_from <= \(bind: cancel.sigmet.validFrom)
            """).all()
        let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        let at = cancel.sigmet.issuedAt ?? cancel.sigmet.validFrom
        let ended = try await w.end(ids, status: "cancelled", at: at)
        for chunk in ended.chunked(500) {
            try await w.sql.update("sigmet").set("cancelled_at", to: at).where("product_id", .in, chunk).run()
        }
    }

    static func input(_ a: SigmetAreaRecord, fetchedAt: Date, sourceID: UInt16 = SourceID.noaaAWC) -> ProductInput {
        let s = a.sigmet
        var geometry: String? = nil
        if let polygon = a.polygon {
            // GeoJSON polygon, [lon, lat], closed ring (RFC 7946).
            let ring = (polygon.ring + [polygon.ring[0]]).map { [$0.lon, $0.lat] }
            if let data = try? JSONSerialization.data(withJSONObject: ["type": "Polygon", "coordinates": [ring]],
                                                      options: [.sortedKeys]) {
                geometry = String(decoding: data, as: UTF8.self)
            }
        }
        var attrs: [String: String] = ["phenomenon": a.phenomenon]
        if let m = a.movement { attrs["movement"] = m }
        let attrsJSON = (try? JSONSerialization.data(withJSONObject: attrs, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return ProductInput(
            kind: "sigmet",
            sourceID: sourceID,
            naturalKey: a.wireID,
            locationICAO: s.fir,
            raw: s.raw,
            issuedAt: s.issuedAt ?? s.validFrom,
            validFrom: s.validFrom,
            validTo: s.validTo,
            attrs: attrsJSON,
            geometry: geometry,
            bbox: a.polygon?.boundingBox,
            fetchedAt: fetchedAt,
            typed: .sigmet(SigmetRow(
                wireID: a.wireID, fir: s.fir, firName: s.firName.map { String($0.prefix(80)) },
                issuer: s.issuer.flatMap { $0.count <= 4 ? $0 : nil }, series: String(s.series.prefix(16)),
                areaIndex: a.areaIndex, hazard: s.hazard.map { String($0.prefix(8)) },
                qualifier: s.qualifier.map { String($0.prefix(80)) }, observed: s.observed,
                baseFL: s.baseFt.map { $0 / 100 }, topFL: s.topFt.map { $0 / 100 },
                moveDir: s.direction.map { String($0.prefix(4)) }, moveKt: s.speed.flatMap { Int($0) },
                intensity: s.change.map { String($0.prefix(8)) }, validFrom: s.validFrom, validTo: s.validTo,
                undrawn: a.undrawn, cancelsSeries: a.cancelsSeries.map { String($0.prefix(16)) })))
    }
}
