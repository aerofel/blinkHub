import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// Named watches of an operator (`/ops/v1/watches`, scope `watch`). A watch is a subscription with `owner_kind`
/// `operator` and `owner_ref` = the token's consumer name, matched by the same engine as the app's subscriptions; its
/// `last_seq` is the stored cursor of "what changed since". The device API never sees these rows, and push skips them.
///
/// - `GET /ops/v1/watches`, `GET /ops/v1/watches/{name}` (`404` when absent)
/// - `PUT /ops/v1/watches/{name}`: create (`201`) or replace (`200`); a changed scope appends `new`/`remove` events
/// - `DELETE /ops/v1/watches/{name}`: `204`, also when absent
struct OpsWatchController: RouteCollection {
    static let ownerKind = "operator"
    static let maxPerOwner = 20
    /// Stored as `valid_until` of a watch without expiry (the column is NOT NULL); answered as no `validUntil`.
    static let noExpiry = Date(timeIntervalSince1970: 4_102_444_800)  // 2100-01-01T00:00:00Z

    func boot(routes: any RoutesBuilder) throws {
        let watches = routes.grouped("watches")
        watches.get(use: list)
        watches.get(":flightKey", use: get)
        watches.on(.PUT, ":flightKey", body: .collect(maxSize: "256kb"), use: put)
        watches.delete(":flightKey", use: delete)
    }

    func list(req: Request) async throws -> OpsWatchesResponse {
        let owner = try req.auth.require(ServiceSession.self).name
        return OpsWatchesResponse(watches: try await Self.load(owner: owner, name: nil, req.db as! any SQLDatabase))
    }

    func get(req: Request) async throws -> OpsWatchResponse {
        let owner = try req.auth.require(ServiceSession.self).name
        let name = try SubscriptionController.flightKey(req)
        guard let watch = try await Self.load(owner: owner, name: name, req.db as! any SQLDatabase).first else {
            throw APIError(status: .notFound, code: "not_found", message: "no such watch")
        }
        return OpsWatchResponse(watch: watch)
    }

    func put(req: Request) async throws -> Response {
        let owner = try req.auth.require(ServiceSession.self).name
        let name = try SubscriptionController.flightKey(req)
        let body = try req.content.decode(OpsWatchRequest.self)
        let now = req.hub.now()
        if let until = body.validUntil, until >= Self.noExpiry {
            throw APIError.badRequest("validUntil is before 2100; leave it out for no expiry")
        }
        let input = try SubscriptionController.validate(
            SubscriptionRequest(airports: body.airports ?? [], firs: body.firs, corridor: body.corridor,
                                limits: body.limits, validUntil: body.validUntil ?? Self.noExpiry,
                                products: body.products),
            now: now, maxValidity: nil)
        let validUntil = body.validUntil ?? Self.noExpiry

        let created = try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql -> Bool in
            let fields: SQLQueryString = """
                airports = \(bind: input.airportsJSON), firs = \(bind: input.firsJSON), corridor = \(bind: input.corridorText),
                half_width_nm = \(bind: input.scope.halfWidthNM), limits = \(bind: input.limitsJSON),
                products = \(bind: input.productsJSON), valid_until = \(bind: validUntil), updated_at = \(bind: now)
                """
            guard let existing = try await Self.find(owner: owner, name: name, sql) else {
                let count = try await sql.raw("""
                    SELECT COUNT(*) AS n FROM subscription
                    WHERE owner_kind = \(bind: Self.ownerKind) AND owner_ref = \(bind: owner)
                    """).all().first?.decode(column: "n", as: Int.self) ?? 0
                guard count < Self.maxPerOwner else {
                    throw APIError.badRequest("at most \(Self.maxPerOwner) watches", code: "too_many_watches")
                }
                let id = UUID()
                try await sql.raw("""
                    INSERT INTO subscription (id, owner_kind, owner_ref, device_id, flight_key, airports, firs, products,
                      valid_until, created_at, updated_at)
                    VALUES (\(bind: id), \(bind: Self.ownerKind), \(bind: owner), NULL, \(bind: name), '[]', '[]', '[]',
                      \(bind: validUntil), \(bind: now), \(bind: now))
                    """).run()
                try await sql.raw("UPDATE subscription SET \(fields) WHERE id = \(bind: id)").run()
                return true
            }
            if existing.isLive(at: now), existing.scope != input.scope {
                let old = try await HeldItems.load(existing.scope, on: sql, now: now)
                let new = try await HeldItems.load(input.scope, on: sql, now: now)
                let events = SubscriptionMatcher.difference(old: old, new: new, oldScope: existing.scope,
                                                            newScope: input.scope)
                try await SubscriptionStore.append(events, to: existing.id, lastSeq: existing.lastSeq, now: now, sql)
            }
            try await sql.raw("UPDATE subscription SET \(fields), expired_at = NULL WHERE id = \(bind: existing.id)").run()
            return false
        }
        guard let watch = try await Self.load(owner: owner, name: name, req.db as! any SQLDatabase).first else {
            throw APIError(status: .notFound, code: "not_found", message: "no such watch")
        }
        return try await OpsWatchResponse(watch: watch, created: created)
            .encodeResponse(status: created ? .created : .ok, for: req)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let owner = try req.auth.require(ServiceSession.self).name
        let name = try SubscriptionController.flightKey(req)
        try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql in
            try await sql.raw("""
                DELETE FROM subscription
                WHERE owner_kind = \(bind: Self.ownerKind) AND owner_ref = \(bind: owner) AND flight_key = \(bind: name)
                """).run()
        }
        return .noContent
    }

    // MARK: - Storage

    static func find(owner: String, name: String, _ sql: any SQLDatabase) async throws -> SubscriptionRecord? {
        try await sql.raw("""
            SELECT \(SubscriptionStore.columns) FROM subscription
            WHERE owner_kind = \(bind: ownerKind) AND owner_ref = \(bind: owner) AND flight_key = \(bind: name)
            """).all().first.map(SubscriptionStore.record)
    }

    /// The owner's watches (or the one named), as wire objects.
    static func load(owner: String, name: String?, _ sql: any SQLDatabase) async throws -> [OpsWatch] {
        var query: SQLQueryString = """
            SELECT \(SubscriptionStore.columns), created_at, updated_at FROM subscription
            WHERE owner_kind = \(bind: ownerKind) AND owner_ref = \(bind: owner)
            """
        if let name { query = query + " AND flight_key = \(bind: name)" }
        return try await sql.raw(query + " ORDER BY flight_key").all().map { row in
            let r = try SubscriptionStore.record(row)
            return OpsWatch(
                name: r.flightKey, airports: r.scope.airports, firs: r.scope.firs,
                corridor: r.scope.corridor.map { CorridorSpec(encoded: Corridor.encode($0.polyline),
                                                              halfWidthNM: r.scope.halfWidthNM) },
                limits: r.limits, products: r.scope.products,
                validUntil: r.validUntil >= noExpiry ? nil : r.validUntil, lastSeq: r.lastSeq,
                createdAt: try row.decode(column: "created_at", as: Date.self),
                updatedAt: try row.decode(column: "updated_at", as: Date.self))
        }
    }
}

extension OpsWatchResponse: Content {}
extension OpsWatchesResponse: Content {}
extension OpsWatchRequest: Content {}
