import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit

/// Turns events into APNs pushes (plan §20 task 10). Run by the stream hub after every commit of the subscription lock,
/// outside the lock: no network call ever holds it. For each device subscription with events beyond `push_seq` (or a
/// background push owed), the events an open socket acknowledged are skipped, the rest go through `PushPolicy`, and
/// `push_seq` advances only when the pushes are done (or cannot be done). The push columns are written only here.
struct PushDispatcher: AfterCommitRunner {
    let service: PushService
    /// Events an open socket has not acknowledged this long after they were written follow the push rules.
    let ackGrace: TimeInterval
    static let batch = 500
    /// Alerts stay deliverable for 6 h (an oceanic sector can be offline that long), background pushes for 1 h.
    static let alertLifetime: TimeInterval = 6 * 3600
    static let backgroundLifetime: TimeInterval = 3600

    func run(streams: StreamHub) async {
        do {
            try await dispatch(streams: streams)
        } catch {
            service.logger.warning("push dispatch failed: \(String(describing: error).prefix(300))")
        }
    }

    func dispatch(streams: StreamHub) async throws {
        let sql = service.database as! any SQLDatabase
        let rows = try await sql.raw("""
            SELECT s.id AS sid, s.last_seq, s.push_seq, s.push_background_at, s.push_owed,
                   d.id, d.apns_token, d.apns_environment, d.apns_token_at, d.apns_invalid_at, d.revoked_at,
                   a.apns_topic, a.apns_key_id, a.enabled
            FROM subscription s JOIN device d ON d.id = s.device_id JOIN app a ON a.id = d.app_id
            WHERE s.owner_kind = 'device' AND (s.last_seq > s.push_seq OR s.push_owed = 1)
            ORDER BY s.id
            """).all()
        for r in rows {
            let id = try r.decode(column: "sid", as: UUID.self)
            let lastSeq = try r.decode(column: "last_seq", as: UInt64.self)
            let pushSeq = try r.decode(column: "push_seq", as: UInt64.self)
            let owed = try r.decode(column: "push_owed", as: Bool.self)
            let usable = try r.decode(column: "apns_invalid_at", as: Date?.self) == nil
                && r.decode(column: "revoked_at", as: Date?.self) == nil && r.decode(column: "enabled", as: Bool.self)
            guard usable, let target = try PushService.target(r), await service.hasKey(target.apnsKeyID) else {
                try await store(id, pushSeq: lastSeq, owed: false, backgroundAt: nil, on: sql)
                continue
            }
            try await dispatch(id, target: target, pushSeq: pushSeq, lastSeq: lastSeq, owed: owed,
                               lastBackgroundAt: try r.decode(column: "push_background_at", as: Date?.self),
                               streams: streams, on: sql)
        }
    }

    private func dispatch(_ id: UUID, target: PushTarget, pushSeq: UInt64, lastSeq: UInt64, owed: Bool,
                          lastBackgroundAt: Date?, streams: StreamHub, on sql: any SQLDatabase) async throws {
        let now = service.now()
        let events = try await Self.events(id, after: pushSeq, on: sql)
        var decided = events
        var upTo = events.last?.seq ?? pushSeq
        var owed = owed
        if let acked = await streams.ackedSeq(subscription: id) {
            // A socket is open: what it acknowledged is delivered; what it may still acknowledge waits.
            var prefix: [PushCandidate] = []
            for e in events {
                if e.seq > acked, now.timeIntervalSince(e.createdAt) < ackGrace { break }
                prefix.append(e)
            }
            decided = prefix.filter { $0.seq > acked }
            upTo = prefix.last?.seq ?? pushSeq
            if acked >= lastSeq { owed = false }
        }
        if owed, decided.isEmpty, let newest = try await Self.newest(id, on: sql) { decided = [newest] }
        decided = try await Self.withAlertText(decided, on: sql)

        let plan = PushPolicy.plan(events: decided, now: now, owed: owed, lastBackgroundAt: lastBackgroundAt,
                                   alertBudget: await service.state.alertBudget(device: target.deviceID, now: now))
        let subscriptionID = id.uuidString.lowercased()
        var owedAfter = plan.backgroundOwed
        var backgroundAt: Date? = nil
        if let alert = plan.alert {
            let n = APNsNotification(
                deviceToken: target.token, topic: target.topic, pushType: .alert,
                payload: PushPayload.alert(title: alert.title, body: alert.body,
                                           key: .init(subscriptionID: subscriptionID, event: alert.event)),
                expiration: now + Self.alertLifetime, collapseID: alert.collapseID)
            switch await service.deliver(n, to: target) {
            case .sent: await service.state.recordAlert(device: target.deviceID, now: now)
            case .invalidToken, .dropped: break
            case .deviceThrottled, .retryLater, .keyRefused: return  // retried on a later pass until stale
            }
        }
        if let event = plan.background {
            let n = APNsNotification(
                deviceToken: target.token, topic: target.topic, pushType: .background,
                payload: PushPayload.background(key: .init(subscriptionID: subscriptionID, event: event)),
                expiration: now + Self.backgroundLifetime, collapseID: nil)
            switch await service.deliver(n, to: target) {
            case .sent: backgroundAt = now
            case .invalidToken, .dropped: owedAfter = false
            case .deviceThrottled, .retryLater, .keyRefused: owedAfter = true
            }
        }
        if upTo != pushSeq || owedAfter != owed || backgroundAt != nil {
            try await store(id, pushSeq: upTo, owed: owedAfter, backgroundAt: backgroundAt, on: sql)
        }
    }

    private func store(_ id: UUID, pushSeq: UInt64, owed: Bool, backgroundAt: Date?, on sql: any SQLDatabase)
        async throws {
        try await sql.raw("""
            UPDATE subscription SET push_seq = GREATEST(push_seq, \(bind: pushSeq)), push_owed = \(bind: owed),
              push_background_at = COALESCE(\(bind: backgroundAt), push_background_at)
            WHERE id = \(bind: id)
            """).run()
    }

    static func candidate(_ r: any SQLRow) throws -> (PushCandidate, UInt64?) {
        (PushCandidate(
            seq: try r.decode(column: "seq", as: UInt64.self),
            kind: try r.decode(column: "kind", as: String.self),
            icao: try r.decode(column: "icao", as: String?.self),
            ref: try r.decode(column: "ref", as: String?.self),
            action: try r.decode(column: "action", as: String.self),
            significance: Significance(rawValue: try r.decode(column: "significance", as: String.self)) ?? .info,
            lastMinute: try r.decode(column: "last_minute", as: Bool.self),
            createdAt: try r.decode(column: "created_at", as: Date.self)),
         try r.decode(column: "product_id", as: UInt64?.self))
    }

    static let eventColumns: SQLQueryString = "seq, kind, icao, ref, action, significance, last_minute, created_at, product_id"

    /// The events after `after`, oldest first; each with its product id kept in `text` until `withAlertText`.
    static func events(_ id: UUID, after: UInt64, on sql: any SQLDatabase) async throws -> [PushCandidate] {
        try await sql.raw("""
            SELECT \(eventColumns) FROM subscription_event
            WHERE subscription_id = \(bind: id) AND seq > \(bind: after) ORDER BY seq LIMIT \(unsafeRaw: String(batch))
            """).all().map { r in
                let (c, product) = try candidate(r)
                var e = c
                e.text = product.map { "#\($0)" }
                return e
            }
    }

    static func newest(_ id: UUID, on sql: any SQLDatabase) async throws -> PushCandidate? {
        try await sql.raw("""
            SELECT \(eventColumns) FROM subscription_event WHERE subscription_id = \(bind: id) ORDER BY seq DESC LIMIT 1
            """).all().first.map { try candidate($0).0 }
    }

    /// Replaces the product marker in `text` with the NOTAM's designator and item E for alert-worthy events.
    static func withAlertText(_ events: [PushCandidate], on sql: any SQLDatabase) async throws -> [PushCandidate] {
        func product(_ e: PushCandidate) -> UInt64? {
            guard let t = e.text, t.hasPrefix("#") else { return nil }
            return UInt64(t.dropFirst())
        }
        let ids = events.filter { PushPolicy.classify($0) == .alert }.compactMap(product)
        var texts: [UInt64: String] = [:]
        for chunk in ids.chunked(500) where !chunk.isEmpty {
            for r in try await sql.raw("""
                SELECT product_id, series, number, year, text_e FROM notam WHERE product_id IN (\(binds: chunk))
                """).all() {
                let designator = NotamDesignator(series: try r.decode(column: "series", as: String.self),
                                                 number: try r.decode(column: "number", as: Int.self),
                                                 year: try r.decode(column: "year", as: Int.self)).designator
                let textE = try r.decode(column: "text_e", as: String?.self) ?? ""
                texts[try r.decode(column: "product_id", as: UInt64.self)] = "\(designator) \(textE)"
            }
        }
        return events.map { e in
            var e = e
            e.text = product(e).flatMap { texts[$0] }
            return e
        }
    }
}
