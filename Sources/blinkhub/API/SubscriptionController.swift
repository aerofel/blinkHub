import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// Flight subscriptions and their events (contract §4–6, plan §6.6, §19):
///
/// - `PUT /v1/subscriptions/{flightKey}`: create or update; a changed scope appends `new`/`remove` events for the
///   difference; a new or revived subscription answers `snapshotRequired: true`.
/// - `DELETE /v1/subscriptions/{flightKey}`: `204`, also when there is none.
/// - `GET /v1/subscriptions/{id}/snapshot`: everything the subscription holds and the `lastSeq` it reflects.
/// - `GET /v1/changes?subscription=…&after=…[&inline=1][&inventory=1]`: the events since `after`, coalesced.
struct SubscriptionController: RouteCollection {
    static let maxPerDevice = 20
    static let maxPolylinePoints = 2000
    static let maxValidity: TimeInterval = 72 * 3600
    static let maxEventsPerAnswer = 300

    func boot(routes: any RoutesBuilder) throws {
        let subscriptions = routes.grouped("subscriptions")
        subscriptions.on(.PUT, ":flightKey", body: .collect(maxSize: "256kb"), use: put)
        subscriptions.delete(":flightKey", use: delete)
        subscriptions.get(":id", "snapshot", use: snapshot)
        routes.get("changes", use: changes)
    }

    // MARK: - PUT / DELETE

    func put(req: Request) async throws -> SubscriptionResponse {
        let session = try req.auth.require(DeviceSession.self)
        let flightKey = try Self.flightKey(req)
        let body = try req.content.decode(SubscriptionRequest.self)
        let now = req.hub.now()
        let input = try Self.validate(body, now: now)
        let device = session.deviceID

        let result = try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql -> SubscriptionResponse in
            let fields: SQLQueryString = """
                airports = \(bind: input.airportsJSON), firs = \(bind: input.firsJSON), corridor = \(bind: input.corridorText),
                half_width_nm = \(bind: input.scope.halfWidthNM), package_created_at = \(bind: body.packageCreatedAt),
                limits = \(bind: input.limitsJSON), products = \(bind: input.productsJSON),
                valid_until = \(bind: body.validUntil), updated_at = \(bind: now)
                """
            guard let existing = try await SubscriptionStore.find(device: device, flightKey: flightKey, sql) else {
                let live = try await sql.raw("""
                    SELECT COUNT(*) AS n FROM subscription
                    WHERE device_id = \(bind: device) AND valid_until > \(bind: now) AND expired_at IS NULL
                    """).all().first?.decode(column: "n", as: Int.self) ?? 0
                guard live < Self.maxPerDevice else {
                    throw APIError.badRequest("at most \(Self.maxPerDevice) subscriptions per device",
                                              code: "too_many_subscriptions")
                }
                let id = UUID()
                try await sql.raw("""
                    INSERT INTO subscription (id, owner_kind, device_id, flight_key, airports, firs, products, valid_until,
                      created_at, updated_at)
                    VALUES (\(bind: id), 'device', \(bind: device), \(bind: flightKey), '[]', '[]', '[]', \(bind: now),
                      \(bind: now), \(bind: now))
                    """).run()
                try await sql.raw("UPDATE subscription SET \(fields) WHERE id = \(bind: id)").run()
                return SubscriptionResponse(subscriptionID: id.uuidString.lowercased(), lastSeq: 0,
                                            snapshotRequired: true, validUntil: body.validUntil)
            }
            var lastSeq = existing.lastSeq
            let revived = !existing.isLive(at: now)
            if !revived, existing.scope != input.scope {
                let old = try await HeldItems.load(existing.scope, on: sql, now: now)
                let new = try await HeldItems.load(input.scope, on: sql, now: now)
                let events = SubscriptionMatcher.difference(old: old, new: new, oldScope: existing.scope,
                                                            newScope: input.scope)
                lastSeq = try await SubscriptionStore.append(events, to: existing.id, lastSeq: lastSeq, now: now, sql)
            }
            try await sql.raw("UPDATE subscription SET \(fields), expired_at = NULL WHERE id = \(bind: existing.id)").run()
            return SubscriptionResponse(subscriptionID: existing.id.uuidString.lowercased(), lastSeq: lastSeq,
                                        snapshotRequired: revived, validUntil: body.validUntil)
        }
        return result
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let session = try req.auth.require(DeviceSession.self)
        let flightKey = try Self.flightKey(req)
        try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql in
            try await sql.raw("""
                DELETE FROM subscription WHERE device_id = \(bind: session.deviceID) AND flight_key = \(bind: flightKey)
                """).run()
        }
        return .noContent
    }

    // MARK: - Snapshot

    func snapshot(req: Request) async throws -> SnapshotResponse {
        let session = try req.auth.require(DeviceSession.self)
        let id = try Self.subscriptionID(req.parameters.get("id"))
        return try await Self.snapshot(id, device: session.deviceID, req: req)
    }

    /// The snapshot of a device's subscription at the start of the current minute; also the body of its bundle.
    static func snapshot(_ id: UUID, device: UUID, req: Request) async throws -> SnapshotResponse {
        let now = Self.minute(req.hub.now())
        let (record, held) = try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql in
            let record = try await Self.owned(id, by: device, sql)
            return (record, try await HeldItems.load(record.scope, on: sql, now: now))
        }
        let metars = held.metars.compactMap { if case .metar(let m) = $0.item { m } else { nil } }
        let tafs = held.tafs.compactMap { if case .taf(let t) = $0.item { t } else { nil } }
        let scope = record.scope
        let weatherIDs = scope.wants("metar") || scope.wants("taf") ? scope.airports : []
        let weatherCoverage = try await WeatherController.coverage(ids: weatherIDs, metars: metars, tafs: tafs,
                                                                   on: req.db, now: now)
        var notamCoverage: [String: Coverage] = [:]
        if scope.wants("notam") {
            let c = req.hub.nms != nil ? try await NotamController.coverage(on: req.db, now: now) : Coverage.none
            for location in scope.notamLocations { notamCoverage[location] = c }
        }
        let sigmetHealth = try await FeedHealth.read(sourceID: SourceID.noaaAWC, feed: "sigmet", on: req.db)
        let advisoryHealth = try await FeedHealth.read(sourceID: SourceID.noaaTG, feed: "advisory", on: req.db)
        return SnapshotResponse(
            subscriptionID: record.id.uuidString.lowercased(), lastSeq: record.lastSeq, asOf: now,
            validUntil: record.validUntil, metars: metars, tafs: tafs,
            notams: held.notams.compactMap { if case .notam(let n) = $0.item { n } else { nil } },
            sigmets: held.sigmets.compactMap { if case .sigmet(let s) = $0.item { s } else { nil } },
            advisories: held.advisories.compactMap { if case .advisory(let a) = $0.item { a } else { nil } },
            weatherCoverage: weatherCoverage, notamCoverage: notamCoverage,
            sigmetsComplete: sigmetHealth.lastOK != nil && sigmetHealth.failures == 0,
            advisoriesComplete: advisoryHealth.lastOK != nil && advisoryHealth.failures == 0,
            inventory: Inventory.make(held.inventoryKeys),
            notices: Notices.ids(providers: Notices.providers(products: scope.products)),
            feeds: try await FeedAges.read(products: scope.products, on: req.db))
    }

    // MARK: - Changes

    func changes(req: Request) async throws -> ChangesResponse {
        let session = try req.auth.require(DeviceSession.self)
        let id = try Self.subscriptionID(req.query[String.self, at: "subscription"])
        guard let afterText = req.query[String.self, at: "after"], let after = UInt64(afterText) else {
            throw APIError.badRequest("after is a sequence number")
        }
        let inline = try Self.flag(req, "inline")
        let wantsInventory = try Self.flag(req, "inventory")
        let now = Self.minute(req.hub.now())
        let limit = Self.maxEventsPerAnswer

        let (page, products) = try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: req.hub.streams) { sql -> (ChangesResponse, [String]) in
            let record = try await Self.owned(id, by: session.deviceID, sql)
            try EventReader.check(after: after, record: record)
            let page = try await EventReader.read(id, after: after, inline: inline, limit: limit, on: sql)
            let more = page.more
            let lastSeq = more ? page.lastSeq : record.lastSeq
            var inventory: Inventory? = nil
            if wantsInventory, !more {
                inventory = Inventory.make(try await HeldItems.load(record.scope, on: sql, now: now).inventoryKeys)
            }
            return (ChangesResponse(events: page.events, lastSeq: lastSeq, more: more,
                                    asOf: inventory == nil ? nil : now, inventory: inventory), record.scope.products)
        }
        var answer = page
        answer.feeds = try await FeedAges.read(products: products, on: req.db)
        return answer
    }

    /// The start of the minute: the snapshot and the inventory are evaluated (and dated `asOf`) there, so a retry
    /// within the minute gets the same bytes, hence the same ETag and a `304`.
    static func minute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    // MARK: - Validation

    struct Input: Sendable {
        var scope: SubscriptionScope
        var corridorText: String?
        var airportsJSON: String
        var firsJSON: String
        var productsJSON: String
        var limitsJSON: String?
    }

    /// `maxValidity`: how far ahead `validUntil` may be (nil: no limit, for operator watches).
    static func validate(_ body: SubscriptionRequest, now: Date,
                         maxValidity: TimeInterval? = SubscriptionController.maxValidity) throws -> Input {
        let airports = try NotamController.parseList(body.airports.joined(separator: ","), name: "airports")
        let firs = try NotamController.parseList((body.firs ?? []).joined(separator: ","), name: "firs")
        guard airports.count + firs.count <= MetaController.maxIDs else {
            throw APIError.badRequest("at most \(MetaController.maxIDs) airports and firs together")
        }
        var corridor: Corridor? = nil
        var halfWidth = SigmetController.defaultHalfWidthNM
        if let spec = body.corridor {
            switch (spec.polyline, spec.encoded) {
            case (let points?, nil):
                guard points.allSatisfy({ $0.count == 2 && abs($0[0]) <= 90 && abs($0[1]) <= 180 }) else {
                    throw APIError.badRequest("corridor.polyline is a list of [lat, lon] pairs")
                }
                corridor = Corridor(polyline: points.map { GeoPoint(lat: $0[0], lon: $0[1]) })
            case (nil, let text?):
                guard let c = Corridor(encodedPolyline: text) else {
                    throw APIError.badRequest("corridor.encoded is not an encoded polyline")
                }
                corridor = c
            default:
                throw APIError.badRequest("corridor has either polyline or encoded")
            }
            guard let c = corridor, (2 ... maxPolylinePoints).contains(c.polyline.count) else {
                throw APIError.badRequest("corridor has 2 to \(maxPolylinePoints) points")
            }
            halfWidth = spec.halfWidthNM ?? halfWidth
            guard (1 ... SigmetController.maxHalfWidthNM).contains(halfWidth) else {
                throw APIError.badRequest("corridor.halfWidthNM is between 1 and \(SigmetController.maxHalfWidthNM)")
            }
        }
        guard !airports.isEmpty || !firs.isEmpty || corridor != nil else {
            throw APIError.badRequest("airports, firs or corridor is required")
        }
        let products = body.products.map { list in list.map { $0.lowercased() } } ?? SubscriptionScope.allProducts
        guard !products.isEmpty, products.allSatisfy(SubscriptionScope.allProducts.contains) else {
            throw APIError.badRequest("products is a list of \(SubscriptionScope.allProducts.joined(separator: ", "))")
        }
        guard body.validUntil > now else { throw APIError.badRequest("validUntil is in the future") }
        if let maxValidity, body.validUntil > now + maxValidity {
            throw APIError.badRequest("validUntil is in the future, at most \(Int(maxValidity / 3600)) h ahead")
        }
        // Stored as an encoded polyline; the scope is built from it, so a repeated PUT compares equal.
        let corridorText = corridor.map { Corridor.encode($0.polyline) }
        let ordered = SubscriptionScope.allProducts.filter(products.contains)
        let scope = SubscriptionScope(airports: airports, firs: firs,
                                      corridor: corridorText.flatMap { Corridor(encodedPolyline: $0) },
                                      halfWidthNM: halfWidth, products: ordered)
        func json<T: Encodable>(_ value: T) -> String {
            String(decoding: (try? WireJSON.encoder().encode(value)) ?? Data("[]".utf8), as: UTF8.self)
        }
        return Input(scope: scope, corridorText: corridorText, airportsJSON: json(airports), firsJSON: json(firs),
                     productsJSON: json(ordered), limitsJSON: body.limits.map(json))
    }

    /// `[A-Za-z0-9_-]{1,64}`: the app sends a SHA-256 in hex (contract §5).
    static func flightKey(_ req: Request) throws -> String {
        guard let key = req.parameters.get("flightKey"), (1 ... 64).contains(key.utf8.count),
              key.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                  || $0 == 0x2D || $0 == 0x5F })
        else { throw APIError.badRequest("flightKey is 1 to 64 letters, digits, '-' or '_'") }
        return key
    }

    static func subscriptionID(_ text: String?) throws -> UUID {
        guard let text, let id = UUID(uuidString: text) else { throw APIError.badRequest("subscription is not an id") }
        return id
    }

    static func flag(_ req: Request, _ name: String) throws -> Bool {
        switch req.query[String.self, at: name]?.lowercased() {
        case nil, "0", "false": false
        case "1", "true": true
        default: throw APIError.badRequest("\(name) is 1 or 0")
        }
    }

    /// The subscription when it belongs to the device; 404 otherwise (another device's id is not revealed).
    static func owned(_ id: UUID, by device: UUID, _ sql: any SQLDatabase) async throws -> SubscriptionRecord {
        guard let record = try await SubscriptionStore.find(id: id, sql), record.ownerKind == "device",
              record.deviceID == device else {
            throw APIError(status: .notFound, code: "not_found", message: "no such subscription")
        }
        return record
    }
}

extension SubscriptionResponse: Content {}
extension SnapshotResponse: Content {}
extension ChangesResponse: Content {}
extension SubscriptionRequest: Content {}
