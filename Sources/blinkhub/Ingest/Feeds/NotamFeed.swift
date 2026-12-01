import BlinkHubCore
import Foundation
import SQLKit

/// NOTAMs of the configured classification from the provider (plan §3.3, §16 task 6). One feed for the full load and
/// the deltas, so the provider never sees two pulls at once. Each run records itself as `notam-full` or
/// `notam-delta`. The production limits apply everywhere: no pull within 180 s of the previous one (also across
/// restarts, from `feed_state`), at most one full pull in 24 h. The pull times are stored before the request is sent.
struct NotamFeed: Feed {
    let sourceID = SourceID.faaNMS
    let name = NotamState.feed
    var schedule = FeedSchedule(interval: .seconds(210), jitter: .seconds(5), retryBase: .seconds(210),
                                retryCap: .seconds(3600))

    static let minSpacing: TimeInterval = 180
    static let fullEvery: TimeInterval = 24 * 3600
    /// The provider accepts at most 24 h back; keep a margin.
    static let maxDeltaBack: TimeInterval = 23 * 3600 + 50 * 60
    /// Delta windows overlap (the provider's times have minute precision); upserts make the overlap harmless.
    static let overlap: TimeInterval = 60
    static let maxInflated = 512 << 20

    enum Mode: Equatable { case full, delta(since: Date), skip(String) }

    /// What to do now, from the stored state.
    static func mode(_ s: NotamState, now: Date) -> Mode {
        if let last = s.lastPullAt, now.timeIntervalSince(last) < minSpacing {
            return .skip("previous pull \(Int(now.timeIntervalSince(last))) s ago")
        }
        let fullAllowed = s.lastFullPullAt.map { now.timeIntervalSince($0) >= fullEvery } ?? true
        if fullAllowed { return .full }
        let floor = now - maxDeltaBack
        let since = max((s.watermark ?? floor) - overlap, floor)
        return .delta(since: since)
    }

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        guard let client = context.services.nms else {
            return FeedOutcome(status: .notModified, note: "NOTAM provider not configured")
        }
        let sql = context.database as! any SQLDatabase
        // The schema first: a pull whose result cannot be stored would be wasted.
        _ = try await sql.raw("SELECT product_id FROM notam LIMIT 1").all()
        let state = try await NotamState.read(sql)
        let now = context.services.now()
        let mode = Self.mode(state, now: now)
        let ingest = NotamIngest(classification: client.classification, writer: context.writer,
                                 runID: context.runID, now: context.services.now)

        switch mode {
        case .skip(let why):
            return FeedOutcome(status: .notModified, note: "skipped: \(why)")

        case .full:
            try await label(context, "notam-full", from: nil, to: now)
            try await NotamState.set("lastPullAt", now, sql)
            try await NotamState.set("lastFullPullAt", now, sql)
            let gz = try await client.fullLoad()
            let result = try await Self.applyFullLoad(gz, ingest: ingest, fetchedAt: now, sql: sql)
            return FeedOutcome(status: .ok, httpStatus: 200, bytesIn: gz.count, stats: result.stats,
                               note: result.note)

        case .delta(let since):
            try await label(context, "notam-delta", from: since, to: now)
            try await NotamState.set("lastPullAt", now, sql)
            let body = try await client.delta(since: since)
            let report: ParseReport<NMSNotamRecord>
            do { report = try NMSGeoJSON.parseQuery(body) } catch { throw NMSError.badAnswer(error.description) }
            let stats = try await ingest.apply(report.records, fetchedAt: now)
            // Only after the commit: a failed run repeats the same window.
            try await NotamState.setWatermark(now, sql)
            return FeedOutcome(status: .ok, httpStatus: 200, bytesIn: body.count, stats: stats,
                               note: AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) }))
        }
    }

    /// Inflates, parses and applies a full-load file, ends what it no longer holds, and moves the watermark to the
    /// file's build time. Shared with `blinkhub notam import`.
    static func applyFullLoad(_ gz: Data, ingest: NotamIngest, fetchedAt: Date, sql: any SQLDatabase) async throws
        -> (stats: WriteStats, note: String?, fileTime: Date) {
        let fileTime = min(Gunzip.modificationTime(gz) ?? fetchedAt - 15 * 60, fetchedAt)
        let report: ParseReport<NMSNotamRecord>
        do {
            report = try NMSGeoJSON.parseFullLoad(try Gunzip.inflate(gz, maxBytes: maxInflated))
        } catch let e as NMSGeoJSON.Failure {
            throw NMSError.badAnswer(e.description)
        }
        var stats = try await ingest.apply(report.records, fetchedAt: fetchedAt)
        stats.ended += try await ingest.reconcile(seen: Set(report.records.map(\.upstreamID)), fileTime: fileTime)
        try await NotamState.set("lastFullFileAt", fileTime, sql)
        let state = try await NotamState.read(sql)
        if state.watermark.map({ $0 < fileTime }) ?? true { try await NotamState.setWatermark(fileTime, sql) }
        let rejects = AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) })
        return (stats, ["full load, \(report.records.count) NOTAMs", rejects].compactMap { $0 }.joined(separator: "; "),
                fileTime)
    }

    /// Names the run row after what it does and records its window.
    private func label(_ context: FeedContext, _ feed: String, from: Date?, to: Date) async throws {
        let sql = context.database as! any SQLDatabase
        try await sql.raw("""
            UPDATE ingestion_run SET feed = \(bind: feed), window_from = \(bind: from), window_to = \(bind: to)
            WHERE id = \(bind: context.runID)
            """).run()
    }
}
