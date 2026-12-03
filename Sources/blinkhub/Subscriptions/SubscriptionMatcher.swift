import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit

/// Turns product changes into subscription events (plan §19 task 6).
///
/// `catchUp` reads the products changed since its stored position up to the current change number, matches them
/// against the subscriptions in force and appends the events, then stores the position. It runs with the subscription
/// lock held: from the background loop every 15 s, and first thing in `PUT`, the snapshot and `/changes`, so an answer
/// always reflects every product committed before it.
enum SubscriptionMatcher {
    /// Product changes read per step.
    static let batch: UInt64 = 5000

    static func catchUp(_ sql: any SQLDatabase, position: UInt64, now: Date) async throws {
        let current = try await NotamQuery.changeSeq(sql)
        var subscriptions = try await SubscriptionStore.active(sql)

        // `subscription.expired`, once.
        for (i, s) in subscriptions.enumerated() where s.validUntil <= now {
            let seq = try await SubscriptionStore.append(
                [.init(kind: "subscription.expired", icao: nil, ref: nil, action: "cancel", issuedAt: s.validUntil,
                       significance: .info)], to: s.id, lastSeq: s.lastSeq, now: now, sql)
            try await sql.raw("UPDATE subscription SET expired_at = \(bind: now) WHERE id = \(bind: s.id)").run()
            subscriptions[i].lastSeq = seq
            subscriptions[i].expiredAt = now
        }
        subscriptions.removeAll { !$0.isLive(at: now) }

        if current > position, !subscriptions.isEmpty {
            let airports = Array(Set(subscriptions.flatMap { $0.scope.wants("metar") || $0.scope.wants("taf") ? $0.scope.airports : [] })).sorted()
            let notamSubs = subscriptions.filter { $0.scope.wants("notam") }
            let notamScope = NotamQuery.Scope(locations: Array(Set(notamSubs.flatMap(\.scope.airports))).sorted(),
                                              firs: Array(Set(notamSubs.flatMap(\.scope.firs))).sorted())
            var from = position
            var lastSeqs = Dictionary(uniqueKeysWithValues: subscriptions.map { ($0.id, $0.lastSeq) })
            while from < current {
                let to = min(from + batch, current)
                let items = try await StoredItems.changed(after: from, upTo: to, airports: airports,
                                                          notamScope: notamScope, on: sql)
                let context = try await Context.load(for: items, on: sql)
                for s in subscriptions {
                    let events = try await events(for: items, subscription: s, context: context, on: sql)
                    lastSeqs[s.id] = try await SubscriptionStore.append(events, to: s.id, lastSeq: lastSeqs[s.id]!,
                                                                        now: now, sql)
                }
                from = to
            }
        }
        if current != position {
            try await sql.raw("""
                UPDATE worker_state SET change_seq = \(bind: current), updated_at = \(bind: now)
                WHERE name = \(bind: SubscriptionStore.lockName)
                """).run()
        }
    }

    /// What deciding events needs beyond the items themselves.
    struct Context: Sendable {
        /// NOTAMs (`location|designator`) that a stored NOTAMR or NOTAMC names: their end needs no event of its own.
        var referenced: Set<String> = []

        static func load(for items: [StoredItem], on sql: any SQLDatabase) async throws -> Context {
            var context = Context()
            let ended = items.compactMap { s -> Notam? in
                if case .notam(let n) = s.item, !s.isActive { n } else { nil }
            }
            guard !ended.isEmpty else { return context }
            for chunk in Array(Set(ended.map(\.location))).sorted().chunked(500) {
                let rows = try await sql.raw("""
                    SELECT p.location_icao, n.ref_series, n.ref_number, n.ref_year FROM product p
                    JOIN notam n ON n.product_id = p.id
                    WHERE p.kind = 'notam' AND n.type IN ('R', 'C') AND p.location_icao IN (\(binds: chunk))
                    """).all()
                for r in rows {
                    guard let series = try r.decode(column: "ref_series", as: String?.self),
                          let number = try r.decode(column: "ref_number", as: Int?.self),
                          let year = try r.decode(column: "ref_year", as: Int?.self)
                    else { continue }
                    let location = try r.decode(column: "location_icao", as: String.self)
                    context.referenced.insert(
                        "\(location)|\(NotamDesignator(series: series, number: number, year: year).designator)")
                }
            }
            return context
        }
    }

    /// The events of one subscription for changed products, in change order.
    static func events(for items: [StoredItem], subscription s: SubscriptionRecord, context: Context,
                       on sql: any SQLDatabase) async throws -> [SubscriptionStore.NewEvent] {
        var out: [SubscriptionStore.NewEvent] = []
        for stored in items where s.scope.matches(stored) {
            if let e = try await event(for: stored, subscription: s, context: context, on: sql) { out.append(e) }
        }
        return out
    }

    /// The event for one changed product in the subscription's scope; nil when it needs none.
    static func event(for stored: StoredItem, subscription s: SubscriptionRecord, context: Context,
                      on sql: any SQLDatabase) async throws -> SubscriptionStore.NewEvent? {
        let item = stored.item
        let base = SubscriptionStore.NewEvent(kind: item.kind, icao: item.icao, ref: item.ref, action: "new",
                                              issuedAt: item.issuedAt, significance: .caution,
                                              productID: stored.productID)
        if !stored.isActive {
            // Ended early (cancelled, superseded). METAR/TAF supersession is the next issue, not an event.
            switch item {
            case .metar, .taf:
                return nil
            case .notam(let n):
                if context.referenced.contains("\(n.location)|\(item.ref)") { return nil }
                return .init(kind: "notam", icao: n.location, ref: item.ref, action: "cancel", issuedAt: nil,
                             significance: .info)
            case .sigmet, .advisory:
                return .init(kind: item.kind, icao: nil, ref: item.ref, action: "cancel", issuedAt: nil,
                             significance: .info)
            }
        }
        switch item {
        case .metar(let m):
            var e = base
            e.significance = try await weatherSignificance(stored, kind: "metar", station: m.station, time: m.observedAt,
                                                           limits: s.limits, on: sql)
            return e
        case .taf(let t):
            var e = base
            e.significance = try await weatherSignificance(stored, kind: "taf", station: t.station, time: t.issuedAt,
                                                           limits: s.limits, on: sql)
            return e
        case .notam(let n):
            var e = base
            let isCancel = n.action == "cancel"
            e.significance = Significance.notam(qCode: n.qCode, textE: stored.textE, isCancel: isCancel)
            e.lastMinute = Significance.isLastMinute(publishedAt: n.publishedAt, packageCreatedAt: s.packageCreatedAt)
            if let r = n.references, n.action != "new" {
                // NOTAMR / NOTAMC: `ref` is the NOTAM replaced or cancelled.
                e.action = isCancel ? "cancel" : "replace"
                e.ref = NotamDesignator(series: r.series, number: r.number, year: r.year).designator
            } else if isCancel {
                return nil  // a NOTAMC without a readable reference cancels nothing the client can name
            }
            return e
        case .sigmet, .advisory:
            return base
        }
    }

    /// METAR/TAF significance against the subscription's limits, compared with the previous report of the station.
    static func weatherSignificance(_ stored: StoredItem, kind: String, station: String, time: Date,
                                    limits: WeatherLimits?, on sql: any SQLDatabase) async throws -> Significance {
        guard let limits, let current = stored.weather else { return .info }
        let row: (any SQLRow)? = if kind == "metar" {
            try await sql.raw("""
                SELECT m.ceiling_ft AS c, m.visibility_m AS v FROM metar m
                WHERE m.station = \(bind: station) AND m.observed_at < \(bind: time) AND m.product_id <> \(bind: stored.productID)
                ORDER BY m.observed_at DESC LIMIT 1
                """).all().first
        } else {
            try await sql.raw("""
                SELECT t.min_ceiling_ft AS c, t.min_visibility_m AS v FROM taf t
                WHERE t.station = \(bind: station) AND t.issued_at < \(bind: time) AND t.product_id <> \(bind: stored.productID)
                ORDER BY t.issued_at DESC LIMIT 1
                """).all().first
        }
        let previous = try row.map {
            WeatherValues(ceilingFt: try $0.decode(column: "c", as: Int?.self), visibilityM: try $0.decode(column: "v", as: Int?.self))
        }
        return Significance.weather(previous: previous, current: current, limits: limits)
    }

    /// The events that take a subscription from what `old` holds to what `new` holds (a `PUT` that changed the
    /// scope): `new` for what entered, `remove` for what left. METAR and TAF by station.
    static func difference(old: HeldItems, new: HeldItems, oldScope: SubscriptionScope, newScope: SubscriptionScope)
        -> [SubscriptionStore.NewEvent] {
        var out: [SubscriptionStore.NewEvent] = []
        // Weather: stations (per kind) that left, and the reports of stations that entered.
        for kind in ["metar", "taf"] {
            let before = Set(oldScope.wants(kind) ? oldScope.airports : [])
            let after = Set(newScope.wants(kind) ? newScope.airports : [])
            for station in before.subtracting(after).sorted() {
                out.append(.init(kind: kind, icao: station, ref: station, action: "remove", issuedAt: nil,
                                 significance: .info))
            }
            let entered = after.subtracting(before)
            for s in (kind == "metar" ? new.metars : new.tafs) where entered.contains(s.item.icao ?? "") {
                out.append(.init(kind: kind, icao: s.item.icao, ref: s.item.ref, action: "new",
                                 issuedAt: s.item.issuedAt, significance: .info, productID: s.productID))
            }
        }
        // NOTAMs, SIGMETs, advisories by identity.
        let oldSets = old.notams + old.sigmets + old.advisories
        let newSets = new.notams + new.sigmets + new.advisories
        let oldIDs = Set(oldSets.map(\.item.identity)), newIDs = Set(newSets.map(\.item.identity))
        for s in oldSets where !newIDs.contains(s.item.identity) {
            out.append(.init(kind: s.item.kind, icao: s.item.icao, ref: s.item.ref, action: "remove", issuedAt: nil,
                             significance: .info))
        }
        for s in newSets where !oldIDs.contains(s.item.identity) {
            out.append(.init(kind: s.item.kind, icao: s.item.icao, ref: s.item.ref, action: "new",
                             issuedAt: s.item.issuedAt, significance: .info, productID: s.productID))
        }
        return out
    }
}

/// Runs the matcher every 15 s (plan §19 task 7), so events exist for push channels even when nobody pulls.
struct SubscriptionMatcherLoop: Sendable {
    let database: any Database
    let now: @Sendable () -> Date
    let hub: StreamHub?
    let logger: Logger
    var interval: Duration = .seconds(15)

    func loop() async {
        while !Task.isCancelled {
            do {
                try await SubscriptionStore.withLock(database, now: now, hub: hub) { _ in }
            } catch {
                logger.warning("subscription matcher failed: \(String(describing: error).prefix(300))")
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }
}
