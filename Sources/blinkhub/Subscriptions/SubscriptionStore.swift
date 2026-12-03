import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit

/// One `subscription` row.
struct SubscriptionRecord: Sendable {
    var id: UUID
    /// `device` (an app install, `deviceID` set) or `operator` (operator tools, named by `ownerRef`). The matcher does
    /// not look at the owner: every live subscription gets events.
    var ownerKind: String
    var ownerRef: String?
    var deviceID: UUID?
    var flightKey: String
    var scope: SubscriptionScope
    var packageCreatedAt: Date?
    var limits: WeatherLimits?
    var validUntil: Date
    var lastSeq: UInt64
    var purgedSeq: UInt64
    var expiredAt: Date?

    func isLive(at now: Date) -> Bool { validUntil > now && expiredAt == nil }
}

/// The subscription tables (plan §19). Every writer first takes the subscription lock (`lock`), so per-subscription
/// sequence numbers are gap-free and the matcher never races a scope change.
enum SubscriptionStore {
    /// The `worker_state` row that is the subscription lock and holds the matcher's product position.
    static let lockName = "subscription-matcher"

    /// Creates the lock row at the current change number when it is missing (no backlog on first use). Runs outside
    /// the locking transaction: a consistent read there would fix that transaction's snapshot before the lock.
    static func prepare(_ db: any Database, now: Date) async throws {
        let sql = db as! any SQLDatabase
        let exists = try await sql.raw("SELECT 1 AS x FROM worker_state WHERE name = \(bind: lockName)").all().first
        guard exists == nil else { return }
        let current = try await NotamQuery.changeSeq(sql)
        try await sql.raw("""
            INSERT IGNORE INTO worker_state (name, change_seq, updated_at) VALUES (\(bind: lockName), \(bind: current), \(bind: now))
            """).run()
    }

    /// Takes the subscription lock in a transaction and returns the matcher's product position. It must be the
    /// transaction's first statement, so that its snapshot includes what the previous holder committed.
    static func lock(_ sql: any SQLDatabase) async throws -> UInt64 {
        guard let row = try await sql.raw("""
            SELECT change_seq FROM worker_state WHERE name = \(bind: lockName) FOR UPDATE
            """).all().first
        else { throw Failure.noLockRow }
        return try row.decode(column: "change_seq", as: UInt64.self)
    }

    enum Failure: Error { case noLockRow }

    /// Runs `body` in one transaction holding the subscription lock, after bringing the events up to date. After the
    /// commit the stream hub is poked: its sockets and the push dispatcher pick up what was appended (plan §20).
    static func withLock<T: Sendable>(_ db: any Database, now: @escaping @Sendable () -> Date, hub: StreamHub?,
                                      _ body: @escaping @Sendable (any SQLDatabase) async throws -> T) async throws -> T {
        try await prepare(db, now: now())
        let result = try await db.transaction { tx in
            let sql = tx as! any SQLDatabase
            let position = try await lock(sql)
            try await SubscriptionMatcher.catchUp(sql, position: position, now: now())
            return try await body(sql)
        }
        hub?.poke()
        return result
    }

    static let columns: SQLQueryString = """
        id, owner_kind, owner_ref, device_id, flight_key, airports, firs, corridor, half_width_nm, package_created_at,
        limits, products, valid_until, last_seq, purged_seq, expired_at
        """

    static func record(_ r: any SQLRow) throws -> SubscriptionRecord {
        func list(_ column: String) throws -> [String] {
            let text = try r.decode(column: column, as: String.self)
            return (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []
        }
        let corridor = try r.decode(column: "corridor", as: String?.self).flatMap { Corridor(encodedPolyline: $0) }
        let limits = try r.decode(column: "limits", as: String?.self)
            .flatMap { try? JSONDecoder().decode(WeatherLimits.self, from: Data($0.utf8)) }
        return SubscriptionRecord(
            id: try r.decode(column: "id", as: UUID.self),
            ownerKind: try r.decode(column: "owner_kind", as: String.self),
            ownerRef: try r.decode(column: "owner_ref", as: String?.self),
            deviceID: try r.decode(column: "device_id", as: UUID?.self),
            flightKey: try r.decode(column: "flight_key", as: String.self),
            scope: SubscriptionScope(airports: try list("airports"), firs: try list("firs"), corridor: corridor,
                                     halfWidthNM: try r.decode(column: "half_width_nm", as: Int.self),
                                     products: try list("products")),
            packageCreatedAt: try r.decode(column: "package_created_at", as: Date?.self),
            limits: limits,
            validUntil: try r.decode(column: "valid_until", as: Date.self),
            lastSeq: try r.decode(column: "last_seq", as: UInt64.self),
            purgedSeq: try r.decode(column: "purged_seq", as: UInt64.self),
            expiredAt: try r.decode(column: "expired_at", as: Date?.self))
    }

    /// Subscriptions still matched, and those due for their `subscription.expired` event.
    static func active(_ sql: any SQLDatabase) async throws -> [SubscriptionRecord] {
        try await sql.raw("SELECT \(columns) FROM subscription WHERE expired_at IS NULL ORDER BY id").all().map(record)
    }

    static func find(id: UUID, _ sql: any SQLDatabase) async throws -> SubscriptionRecord? {
        try await sql.raw("SELECT \(columns) FROM subscription WHERE id = \(bind: id)").all().first.map(record)
    }

    static func find(device: UUID, flightKey: String, _ sql: any SQLDatabase) async throws -> SubscriptionRecord? {
        try await sql.raw("""
            SELECT \(columns) FROM subscription WHERE device_id = \(bind: device) AND flight_key = \(bind: flightKey)
            """).all().first.map(record)
    }

    // MARK: - Events

    /// An event before its sequence number is given.
    struct NewEvent: Sendable {
        var kind: String
        var icao: String?
        var ref: String?
        var action: String
        var issuedAt: Date?
        var significance: Significance
        var lastMinute = false
        /// The product whose current state is the event's inline item; nil for events without one.
        var productID: UInt64?
    }

    /// Appends events to a subscription, numbering them from its `last_seq` + 1. The lock must be held.
    @discardableResult
    static func append(_ events: [NewEvent], to id: UUID, lastSeq: UInt64, now: Date, _ sql: any SQLDatabase) async throws
        -> UInt64 {
        guard !events.isEmpty else { return lastSeq }
        var seq = lastSeq
        for chunk in events.chunked(500) {
            var query: SQLQueryString = """
                INSERT INTO subscription_event (subscription_id, seq, event_id, kind, icao, ref, action, issued_at,
                  created_at, significance, last_minute, product_id) VALUES
                """
            for (i, e) in chunk.enumerated() {
                seq += 1
                query = query + (i == 0 ? " " : ", ") + """
                    (\(bind: id), \(bind: seq), \(bind: UUID()), \(bind: e.kind), \(bind: e.icao), \(bind: e.ref.map { String($0.prefix(64)) }),
                     \(bind: e.action), \(bind: e.issuedAt), \(bind: now), \(bind: e.significance.rawValue),
                     \(bind: e.lastMinute), \(bind: e.productID))
                    """
            }
            try await sql.raw(query).run()
        }
        try await sql.raw("""
            UPDATE subscription SET last_seq = \(bind: seq) WHERE id = \(bind: id)
            """).run()
        return seq
    }
}

extension Inventory {
    /// The inventory of a list of keys: their count and the first 16 hex characters of the SHA-256 of the sorted keys
    /// joined by a line feed.
    static func make(_ keys: [String]) -> Inventory {
        let hash = SHA256.hash(data: Data(canonicalText(keys).utf8))
        return Inventory(count: keys.count, digest: hash.prefix(8).map { String(format: "%02x", $0) }.joined())
    }
}
