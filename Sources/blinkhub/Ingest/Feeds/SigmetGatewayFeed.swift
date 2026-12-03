import BlinkHubCore
import Foundation
import SQLKit

/// SIGMETs that the AWC feed misses, from the NOAA/NWS gateway (plan §21 B), every 5 minutes.
///
/// The `ws`, `wv` and `wc` listings carry no validators: each run reads them and fetches the files whose listed time
/// changed (times in `feed_state.detail`, written with the products). The gateway keeps only the latest bulletin per
/// header, so it cannot replace the AWC feed; a bulletin is stored only when the AWC feed holds no SIGMET of the same
/// FIR, series and start of validity. Gateway copies have their own wire ids (`…-ga`), and end (`superseded`) as soon
/// as the AWC feed has the same SIGMET.
struct SigmetGatewayFeed: Feed {
    let sourceID = SourceID.noaaTG
    let name = "sigmet-gateway"
    var schedule = FeedSchedule(interval: .seconds(300))

    static let directories = ["ws", "wv", "wc"]
    /// A SIGMET is valid for at most 6 h (VA, TC) and is issued up to 12 h ahead for those: older files are ignored.
    static let maxAge: TimeInterval = 12 * 3600
    static let areaPrefix = "g"

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        let services = context.services
        let base = services.config.noaaTGBaseURL
        let now = services.now()
        let sql = context.database as! any SQLDatabase
        let stored = try await Self.storedTimes(sql, feed: name)

        var bytes = 0
        var listed: [(file: GatewayFile, dir: String)] = []
        for dir in Self.directories {
            guard case .body(let data, _, _) = try await services.upstream.fetch(
                "\(base)/data/raw/\(dir)/", validators: Validators(), maxBytes: AdvisoryFeed.maxListingBytes)
            else { continue }
            bytes += data.count
            let files = GatewayListing.parse(String(decoding: data, as: UTF8.self))
            guard !files.isEmpty else { throw AdvisoryFeed.Failure.emptyListing(dir) }
            listed += files.map { ($0, dir) }
        }
        let directory = Dictionary(listed.map { ($0.file.name, $0.dir) }, uniquingKeysWith: { a, _ in a })
        let recent = GatewayListing.latestPerHeader(listed.map(\.file))
            .filter { now.timeIntervalSince($0.modified) < Self.maxAge }
        var times: [String: String] = [:]
        for file in recent { times[file.name] = ISOTime.format(file.modified) }
        let changed = recent.filter { stored[$0.name] != times[$0.name] }

        var areas: [SigmetAreaRecord] = []
        var rejects: [(index: Int, reason: String)] = []
        for (index, file) in changed.enumerated() {
            let url = "\(base)/data/raw/\(directory[file.name] ?? "ws")/\(file.name)"
            guard case .body(let data, _, _) = try await services.upstream.fetch(
                url, validators: Validators(), maxBytes: AdvisoryFeed.maxFileBytes)
            else { continue }
            bytes += data.count
            do {
                if case .sigmet(let s) = try SigmetText.parse(String(decoding: data, as: UTF8.self),
                                                              reference: file.modified), s.validTo > now {
                    areas += AWCSigmetJSON.areas(of: s, areaPrefix: Self.areaPrefix)
                }
            } catch {
                rejects.append((index, "\(file.name): \(error)"))
            }
        }
        var seen = Set<String>()
        let unique = areas.filter { seen.insert($0.wireID).inserted }

        let detail = String(decoding: try JSONSerialization.data(withJSONObject: times, options: [.sortedKeys]),
                            as: UTF8.self)
        let sourceID = self.sourceID, feedName = self.name
        let (stats, gaps) = try await context.writer.write(runID: context.runID) { w in
            // Under the writer lock, so the AWC feed cannot add the same SIGMET in between.
            var missing: [SigmetAreaRecord] = []
            for a in unique where try await !Self.awcHas(a, w.sql) { missing.append(a) }
            _ = try await w.upsert(missing.map { SigmetFeed.input($0, fetchedAt: now, sourceID: sourceID) })
            for cancel in missing where cancel.cancelsSeries != nil {
                try await SigmetFeed.applyCancellation(cancel, in: &w)
            }
            try await Self.endCovered(in: &w, at: now)
            try await w.sql.raw("""
                UPDATE feed_state SET detail = \(bind: detail)
                WHERE source_id = \(bind: sourceID) AND feed = \(bind: feedName)
                """).run()
            return (w.stats, missing.count)
        }
        await services.sigmetCache.invalidate()
        context.logger.debug("sigmet-gateway: \(recent.count) recent files, \(changed.count) fetched, \(unique.count) areas, \(gaps) gaps")
        return FeedOutcome(status: .ok, httpStatus: 200, bytesIn: bytes, stats: stats,
                           note: AWCFile.note(rejects: rejects))
    }

    /// `<fir>-<series>-<valid from>`: the part of a wire id that the AWC and gateway copies of a SIGMET share.
    static func baseID(_ wireID: String) -> String {
        String(wireID[..<(wireID.lastIndex(of: "-") ?? wireID.endIndex)])
    }

    /// Whether the AWC feed holds (or held) a SIGMET of the same FIR, series and start of validity.
    static func awcHas(_ a: SigmetAreaRecord, _ sql: any SQLDatabase) async throws -> Bool {
        try await !sql.raw("""
            SELECT id FROM product
            WHERE kind = 'sigmet' AND source_id = \(bind: SourceID.noaaAWC)
              AND natural_key LIKE \(bind: baseID(a.wireID) + "-%")
            LIMIT 1
            """).all().isEmpty
    }

    /// Ends the active gateway copies whose SIGMET the AWC feed now has. Called by both SIGMET feeds.
    static func endCovered(in w: inout WriteContext, at now: Date) async throws {
        let rows = try await w.sql.raw("""
            SELECT g.id FROM product g
            WHERE g.kind = 'sigmet' AND g.source_id = \(bind: SourceID.noaaTG) AND g.status = 'active'
              AND EXISTS (SELECT 1 FROM product a
                          WHERE a.kind = 'sigmet' AND a.source_id = \(bind: SourceID.noaaAWC)
                            AND a.natural_key LIKE CONCAT(SUBSTRING_INDEX(g.natural_key, '-', 3), '-%'))
            """).all()
        let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        guard !ids.isEmpty else { return }
        _ = try await w.end(ids, status: "superseded", at: now)
    }

    static func storedTimes(_ sql: any SQLDatabase, feed: String) async throws -> [String: String] {
        guard let row = try await sql.raw("""
            SELECT detail FROM feed_state WHERE source_id = \(bind: SourceID.noaaTG) AND feed = \(bind: feed)
            """).all().first,
            let text = try row.decode(column: "detail", as: String?.self)
        else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]
    }
}
