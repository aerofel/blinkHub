import Fluent
import Foundation
import Logging
import SQLKit

/// Expiry each minute and purge each hour (plan §5.7).
struct Housekeeping: Sendable {
    let database: any Database
    let services: HubServices
    let logger: Logger

    static let batch = 1000

    func loop() async {
        var lastPurge = Date.distantPast
        while !Task.isCancelled {
            do {
                try await expire()
                if services.now().timeIntervalSince(lastPurge) >= 3600 {
                    try await purge()
                    lastPurge = services.now()
                }
            } catch {
                logger.warning("housekeeping failed: \(String(describing: error).prefix(300))")
            }
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    /// Moves active products past `valid_to` to `expired`; each gets a new `change_seq`. Returns how many. A NOTAM
    /// whose end is estimated (`EST`) is not expired: it stays in force until a NOTAMR or NOTAMC ends it.
    @discardableResult
    func expire() async throws -> Int {
        let sql = database as! any SQLDatabase
        let writer = ProductWriter(database: database, now: services.now)
        var total = 0
        while true {
            let now = services.now()
            let rows = try await sql.raw("""
                SELECT id FROM product
                WHERE status = 'active' AND valid_to IS NOT NULL AND valid_to < \(bind: now)
                  AND NOT EXISTS (SELECT 1 FROM notam n WHERE n.product_id = product.id AND n.is_estimated_end = 1)
                ORDER BY id LIMIT \(unsafeRaw: String(Self.batch))
                """).all()
            let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
            guard !ids.isEmpty else { break }
            let ended = try await writer.write { w in try await w.end(ids, status: "expired", at: now).count }
            total += ended
            if ids.count < Self.batch { break }
        }
        if total > 0 { await services.sigmetCache.invalidate() }
        return total
    }

    struct PurgeCounts: Sendable, Equatable {
        var metar = 0, taf = 0, sigmet = 0, notam = 0, advisory = 0, challenges = 0, tokens = 0, runs = 0
        var subscriptions = 0, events = 0, pushTokens = 0, bundles = 0
    }

    /// Deletes rows past retention, in batches. The latest and previous TAF of a station are always kept.
    @discardableResult
    func purge() async throws -> PurgeCounts {
        let sql = database as! any SQLDatabase
        let now = services.now()
        let h: TimeInterval = 3600
        var counts = PurgeCounts()
        counts.metar = try await deleteProducts(sql, """
            SELECT id FROM product WHERE kind = 'metar' AND issued_at < \(bind: now - 48 * h)
            """)
        counts.taf = try await deleteProducts(sql, """
            SELECT p.id FROM product p
            JOIN (SELECT product_id,
                         ROW_NUMBER() OVER (PARTITION BY station ORDER BY issued_at DESC, product_id DESC) AS rn
                  FROM taf) t ON t.product_id = p.id
            WHERE p.kind = 'taf' AND p.valid_to < \(bind: now - 24 * h) AND t.rn > 2
            """)
        counts.sigmet = try await deleteProducts(sql, """
            SELECT id FROM product WHERE kind = 'sigmet' AND valid_to < \(bind: now - 48 * h)
            """)
        counts.notam = try await purgeNotams(sql, before: now - 7 * 24 * h)
        counts.advisory = try await purgeAdvisories(sql, before: now - 48 * h)
        counts.challenges = try await deleteBatches(sql, table: "attest_challenge", uuidIDs: true, """
            SELECT id FROM attest_challenge WHERE expires_at < \(bind: now - h)
            """)
        counts.tokens = try await deleteBatches(sql, table: "device_token", uuidIDs: true, """
            SELECT id FROM device_token
            WHERE expires_at < \(bind: now - 30 * 24 * h) OR revoked_at < \(bind: now - 30 * 24 * h)
            """)
        counts.runs = try await deleteBatches(sql, table: "ingestion_run", """
            SELECT id FROM ingestion_run WHERE started_at < \(bind: now - 90 * 24 * h)
            """)
        (counts.subscriptions, counts.events) = try await purgeSubscriptions(now: now)
        counts.pushTokens = try await clearInvalidPushTokens(sql, before: now - 30 * 24 * h)
        counts.bundles = try await purgeBundles(sql, now: now)
        return counts
    }

    /// Subscriptions 6 h after `validUntil` (with their events), and events older than 48 h, raising the
    /// subscription's `purged_seq` so that an older position answers 410 (plan §5.7, §19 task 7). Under the
    /// subscription lock, like every subscription writer.
    func purgeSubscriptions(now: Date) async throws -> (subscriptions: Int, events: Int) {
        try await SubscriptionStore.withLock(database, now: services.now, hub: services.streams) { sql in
            let gone = try await sql.raw("""
                SELECT COUNT(*) AS n FROM subscription WHERE valid_until < \(bind: now - 6 * 3600)
                """).all().first?.decode(column: "n", as: Int.self) ?? 0
            try await sql.raw("DELETE FROM subscription WHERE valid_until < \(bind: now - 6 * 3600)").run()
            let cutoff = now - 48 * 3600
            let old = try await sql.raw("""
                SELECT COUNT(*) AS n FROM subscription_event WHERE created_at < \(bind: cutoff)
                """).all().first?.decode(column: "n", as: Int.self) ?? 0
            guard old > 0 else { return (gone, 0) }
            try await sql.raw("""
                UPDATE subscription s JOIN (
                  SELECT subscription_id, MAX(seq) AS top FROM subscription_event
                  WHERE created_at < \(bind: cutoff) GROUP BY subscription_id) x ON x.subscription_id = s.id
                SET s.purged_seq = GREATEST(s.purged_seq, x.top)
                """).run()
            try await sql.raw("DELETE FROM subscription_event WHERE created_at < \(bind: cutoff)").run()
            return (gone, old)
        }
    }

    /// Snapshot bundles past their lifetime (plan §21): a download after that answers 410 anyway.
    private func purgeBundles(_ sql: any SQLDatabase, now: Date) async throws -> Int {
        let n = try await sql.raw("SELECT COUNT(*) AS n FROM bundle WHERE expires_at < \(bind: now)").all().first?
            .decode(column: "n", as: Int.self) ?? 0
        if n > 0 { try await sql.raw("DELETE FROM bundle WHERE expires_at < \(bind: now)").run() }
        return n
    }

    /// APNs tokens marked invalid more than 30 days ago are cleared (plan §20); the mark stays for diagnosis.
    private func clearInvalidPushTokens(_ sql: any SQLDatabase, before: Date) async throws -> Int {
        let n = try await sql.raw("""
            SELECT COUNT(*) AS n FROM device WHERE apns_token IS NOT NULL AND apns_invalid_at < \(bind: before)
            """).all().first?.decode(column: "n", as: Int.self) ?? 0
        guard n > 0 else { return 0 }
        try await sql.raw("""
            UPDATE device SET apns_token = NULL, apns_environment = NULL, apns_token_at = NULL
            WHERE apns_token IS NOT NULL AND apns_invalid_at < \(bind: before)
            """).run()
        return n
    }

    /// Name of the `worker_state` row holding the highest change number of a purged NOTAM: a NOTAM cursor below it
    /// may have missed a removal and answers 410.
    static let notamPurgeHorizon = "notam-purged"

    /// Deletes NOTAMs ended more than 7 days ago (plan §5.7) and raises the purge horizon.
    private func purgeNotams(_ sql: any SQLDatabase, before: Date) async throws -> Int {
        var total = 0
        while true {
            let rows = try await sql.raw("""
                SELECT id, change_seq FROM product
                WHERE kind = 'notam' AND status <> 'active' AND ended_at < \(bind: before)
                LIMIT \(unsafeRaw: String(Self.batch))
                """).all()
            guard !rows.isEmpty else { break }
            let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
            let top = try rows.map { try $0.decode(column: "change_seq", as: UInt64.self) }.max() ?? 0
            try await sql.raw("""
                INSERT INTO worker_state (name, change_seq, updated_at)
                VALUES (\(bind: Self.notamPurgeHorizon), \(bind: top), \(bind: services.now()))
                ON DUPLICATE KEY UPDATE change_seq = GREATEST(change_seq, VALUES(change_seq)), updated_at = VALUES(updated_at)
                """).run()
            try await sql.delete(from: "product").where("id", .in, ids).run()
            total += rows.count
            if rows.count < Self.batch { break }
        }
        return total
    }

    /// Name of the `worker_state` row holding the highest change number of a purged advisory (cursor horizon).
    static let advisoryPurgeHorizon = "advisory-purged"

    /// Deletes advisories ended (superseded, or expired at the end of validity) more than 48 h ago (plan §5.7) and
    /// raises the purge horizon.
    private func purgeAdvisories(_ sql: any SQLDatabase, before: Date) async throws -> Int {
        var total = 0
        while true {
            let rows = try await sql.raw("""
                SELECT id, change_seq FROM product
                WHERE kind IN ('vaa', 'tca') AND status <> 'active' AND ended_at < \(bind: before)
                LIMIT \(unsafeRaw: String(Self.batch))
                """).all()
            guard !rows.isEmpty else { break }
            let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
            let top = try rows.map { try $0.decode(column: "change_seq", as: UInt64.self) }.max() ?? 0
            try await sql.raw("""
                INSERT INTO worker_state (name, change_seq, updated_at)
                VALUES (\(bind: Self.advisoryPurgeHorizon), \(bind: top), \(bind: services.now()))
                ON DUPLICATE KEY UPDATE change_seq = GREATEST(change_seq, VALUES(change_seq)), updated_at = VALUES(updated_at)
                """).run()
            try await sql.delete(from: "product").where("id", .in, ids).run()
            total += rows.count
            if rows.count < Self.batch { break }
        }
        return total
    }

    private func deleteProducts(_ sql: any SQLDatabase, _ select: SQLQueryString) async throws -> Int {
        try await deleteBatches(sql, table: "product", select)
    }

    /// Runs `select` (which yields the `id` column) and deletes those rows, a batch at a time.
    private func deleteBatches(_ sql: any SQLDatabase, table: String, uuidIDs: Bool = false,
                               _ select: SQLQueryString) async throws -> Int {
        var total = 0
        while true {
            let rows = try await sql.raw(select + " LIMIT \(unsafeRaw: String(Self.batch))").all()
            guard !rows.isEmpty else { break }
            if uuidIDs {
                let ids = try rows.map { try $0.decode(column: "id", as: UUID.self) }
                try await sql.delete(from: table).where("id", .in, ids).run()
            } else {
                let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
                try await sql.delete(from: table).where("id", .in, ids).run()
            }
            total += rows.count
            if rows.count < Self.batch { break }
        }
        return total
    }
}
