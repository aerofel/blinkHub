import BlinkHubCore
import Foundation
import SQLKit

/// Reads a subscription's events after a sequence number, coalesced, optionally with their items (plan §19 task 10,
/// §20 task 5). Shared by `GET /v1/changes` and the stream. Needs no lock: events of one subscription are appended in
/// sequence order by one lock holder at a time, so a committed `seq` is never followed by a missing smaller one.
enum EventReader {
    struct Page: Sendable {
        var events: [Event]
        /// The highest sequence number this page covers (coalescing may have dropped the event itself).
        var lastSeq: UInt64
        /// The page stopped at `limit`: read again after `lastSeq`.
        var more: Bool
    }

    /// `409` when `after` is beyond the last event, `410` when events after it were purged.
    static func check(after: UInt64, record: SubscriptionRecord) throws {
        guard after <= record.lastSeq else {
            throw APIError(status: .conflict, code: "sequence_ahead",
                           message: "after is beyond the last event: load a snapshot")
        }
        guard after >= record.purgedSeq else {
            throw APIError(status: .gone, code: "sequence_expired",
                           message: "events after this sequence were purged: load a snapshot")
        }
    }

    static func read(_ id: UUID, after: UInt64, inline: Bool, limit: Int, on sql: any SQLDatabase) async throws
        -> Page {
        let rows = try await sql.raw("""
            SELECT e.seq, e.event_id, e.kind, e.icao, e.ref, e.action, e.issued_at, e.created_at, e.significance,
                   e.last_minute, e.product_id, n.series, n.number, n.year
            FROM subscription_event e LEFT JOIN notam n ON n.product_id = e.product_id
            WHERE e.subscription_id = \(bind: id) AND e.seq > \(bind: after)
            ORDER BY e.seq LIMIT \(unsafeRaw: String(limit + 1))
            """).all()
        let more = rows.count > limit
        var entries: [EventCoalescing.Entry] = []
        var products: [UInt64: UInt64] = [:]  // seq → product
        for r in rows.prefix(limit) {
            let seq = try r.decode(column: "seq", as: UInt64.self)
            let event = Event(
                seq: seq,
                eventID: try r.decode(column: "event_id", as: UUID.self).uuidString.lowercased(),
                kind: try r.decode(column: "kind", as: String.self),
                icao: try r.decode(column: "icao", as: String?.self),
                ref: try r.decode(column: "ref", as: String?.self),
                action: try r.decode(column: "action", as: String.self),
                issuedAt: try r.decode(column: "issued_at", as: Date?.self),
                sentAt: try r.decode(column: "created_at", as: Date.self),
                significance: Significance(rawValue: try r.decode(column: "significance", as: String.self)) ?? .info,
                lastMinute: try r.decode(column: "last_minute", as: Bool.self))
            var held: String? = nil
            if let series = try r.decode(column: "series", as: String?.self),
               let number = try r.decode(column: "number", as: Int?.self),
               let year = try r.decode(column: "year", as: Int?.self) {
                held = NotamDesignator(series: series, number: number, year: year).designator
            }
            if let p = try r.decode(column: "product_id", as: UInt64?.self) { products[seq] = p }
            entries.append(.init(event: event, heldRef: event.action == "replace" ? held : nil))
        }
        var events = EventCoalescing.coalesce(entries)
        if inline {
            let items = try await StoredItems.byID(events.compactMap { products[$0.seq] }, on: sql)
            for i in events.indices {
                events[i].item = products[events[i].seq].flatMap { items[$0]?.item }
            }
        }
        return Page(events: events, lastSeq: entries.last?.event.seq ?? after, more: more)
    }
}
