import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// Products written straight through the product writer, for the subscription tests.
enum SubData {
    static let hour: TimeInterval = 3600

    static func metar(_ station: String, at t: Date, ceiling: Int?, visibility: Int? = 9999) -> ProductInput {
        ProductInput(kind: "metar", sourceID: SourceID.noaaAWC, naturalKey: "\(station)|\(Int(t.timeIntervalSince1970))|",
                     locationICAO: station, raw: "METAR \(station) \(Int(t.timeIntervalSince1970)) \(ceiling ?? 0)",
                     issuedAt: t, validFrom: t, validTo: nil, fetchedAt: t,
                     typed: .metar(MetarRow(station: station, observedAt: t, reportType: "METAR", isCorrected: false,
                                            isAuto: nil, visibilityM: visibility, ceilingFt: ceiling, windDirDeg: nil,
                                            windKt: nil, gustKt: nil, tempC: nil, dewpointC: nil, qnhHPa: nil)))
    }

    static func notam(_ number: Int, at location: String, type: String = "N", references: Int? = nil,
                      qCode: String = "QMXLC", fir: String = "NWWW", scope: String = "A", lat: Double? = nil,
                      lon: Double? = nil, radius: Int? = nil, published: Date) -> ProductInput {
        let designator = String(format: "A%04d/26", number)
        let kind = ["N": "NOTAMN", "R": "NOTAMR", "C": "NOTAMC"][type]!
        let ref = references.map { String(format: " A%04d/26", $0) } ?? ""
        return ProductInput(
            kind: "notam", sourceID: SourceID.faaNMS, naturalKey: "U\(number)-\(location)", locationICAO: location,
            raw: "\(designator) \(kind)\(ref)\nQ) \(fir)/\(qCode)/IV/NBO/\(scope)/000/999/\(lat ?? 0)\(lon ?? 0)\nA) \(location) E) TEST \(number)",
            issuedAt: published, validFrom: published, validTo: nil, fetchedAt: published,
            typed: .notam(NotamRow(
                upstreamID: "U\(number)-\(location)", classification: "INTERNATIONAL", accountID: nil, series: "A",
                number: number, year: 2026, type: type, refSeries: references == nil ? nil : "A", refNumber: references,
                refYear: references == nil ? nil : 2026, location: location, affectedFIR: fir, qCode: qCode,
                qTraffic: "IV", qPurpose: "NBO", qScope: scope, qLowerFL: 0, qUpperFL: 999, qLat: lat, qLon: lon,
                qRadiusNM: radius, validFrom: published, validTo: nil, isPermanent: true, isEstimatedEnd: false,
                schedule: nil, lowerLimit: nil, upperLimit: nil, textE: "TEST \(number)", publishedAt: published,
                upstreamUpdated: nil)))
    }

    /// A SIGMET whose area is a small triangle with a corner at `lat`, `lon`.
    static func sigmet(_ id: String, fir: String, lat: Double, lon: Double, at t: Date) -> ProductInput {
        let ring = [[lon, lat], [lon + 1, lat], [lon + 1, lat + 1], [lon, lat]]
        let geometry = String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "Polygon", "coordinates": [ring]],
                                                                    options: [.sortedKeys]), as: UTF8.self)
        return ProductInput(
            kind: "sigmet", sourceID: SourceID.noaaAWC, naturalKey: id, locationICAO: fir, raw: "SIGMET \(id)",
            issuedAt: t, validFrom: t, validTo: t + 4 * hour, attrs: #"{"phenomenon":"EMBD TS"}"#, geometry: geometry,
            fetchedAt: t,
            typed: .sigmet(SigmetRow(wireID: id, fir: fir, firName: nil, issuer: nil, series: "1", areaIndex: 0,
                                     hazard: "TS", qualifier: nil, observed: true, baseFL: nil, topFL: 450, moveDir: nil,
                                     moveKt: nil, intensity: nil, validFrom: t, validTo: t + 4 * hour, undrawn: nil,
                                     cancelsSeries: nil)))
    }

    @discardableResult
    static func write(_ app: Application, _ inputs: [ProductInput], now: @escaping @Sendable () -> Date) async throws
        -> [UInt64] {
        let writer = ProductWriter(database: app.db, now: now)
        return try await writer.write { w in
            let ids = try await w.upsert(inputs).map(\.productID)
            let stations = Set(inputs.filter { $0.kind == "metar" }.compactMap(\.locationICAO))
            if !stations.isEmpty { try await w.keepLatestActive(kind: "metar", sourceID: SourceID.noaaAWC, locations: stations) }
            return ids
        }
    }

    static func end(_ app: Application, _ ids: [UInt64], status: String, now: @escaping @Sendable () -> Date) async throws {
        let writer = ProductWriter(database: app.db, now: now)
        try await writer.write { w in _ = try await w.end(ids, status: status, at: w.now) }
    }
}

/// A minimal client: the snapshot's NOTAM/SIGMET/advisory set, with events applied the documented way.
struct ClientState {
    var held: Set<String>

    init(_ snapshot: SnapshotResponse) {
        held = Set(snapshot.notams.map(Inventory.key(notam:)) + snapshot.sigmets.map(Inventory.key(sigmet:))
            + snapshot.advisories.map(Inventory.key(advisory:)))
    }

    static func key(kind: String, icao: String?, ref: String) -> String {
        kind == "notam" ? "notam|\(icao ?? "")|\(ref)" : "\(kind)|\(ref)"
    }

    mutating func apply(_ e: Event) {
        guard ["notam", "sigmet", "advisory"].contains(e.kind) else { return }
        func hold() {
            switch e.item {
            case .notam(let n)?: held.insert(Inventory.key(notam: n))
            case .sigmet(let s)?: held.insert(Inventory.key(sigmet: s))
            case .advisory(let a)?: held.insert(Inventory.key(advisory: a))
            default: break
            }
        }
        func drop() {
            guard let ref = e.ref else { return }
            if e.kind == "advisory" { held = held.filter { !$0.hasSuffix("|\(ref)") } } else {
                held.remove(Self.key(kind: e.kind, icao: e.icao, ref: ref))
            }
        }
        switch e.action {
        case "new", "update": hold()
        case "replace": drop(); hold()
        default: drop()  // cancel, remove
        }
    }

    var inventory: Inventory { Inventory.make(Array(held)) }
}

extension DatabaseTests {
    @Suite struct SubscriptionTests {
        let clock = TestClock()

        var dependencies: Dependencies {
            var d = Dependencies()
            d.now = clock.function
            d.deviceRequestsPerMinute = 10_000
            return d
        }

        /// Noumea to Nadi: NZZO NOTAMs near (-20, 172) are on the route, those near (-40, 175) are not.
        static let route = [[-22.0146, 166.2129], [-17.7553, 177.4431]]

        func request(airports: [String] = ["NWWW", "NFFN"], firs: [String] = ["NZZO"],
                     route: [[Double]] = SubscriptionTests.route, validFor: TimeInterval = 20 * 3600)
            -> SubscriptionRequest {
            SubscriptionRequest(airports: airports, firs: firs,
                                corridor: CorridorSpec(polyline: route, halfWidthNM: 150), packageCreatedAt: clock.now,
                                limits: WeatherLimits(minCeilingFt: 400, minVisibilityM: 1500),
                                validUntil: clock.now + validFor)
        }

        func prepare(_ app: Application) async throws -> (String, String) {
            try await TestDatabase.reset(app)
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                       allowDevelopment: false, on: app.db, now: clock.now)
            let a = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db, now: clock.now)
            let b = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db, now: clock.now)
            return (a.token, b.token)
        }

        static func send(_ app: Application, _ method: HTTPMethod, _ path: String, token: String,
                         body: SubscriptionRequest? = nil) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.testing().test(method, path, headers: ["Authorization": "Bearer \(token)"], beforeRequest: { req in
                if let body { try req.content.encode(body) }
            }, afterResponse: { response = $0 })
            return try #require(response)
        }

        static func decode<T: Decodable>(_ type: T.Type, _ res: TestingHTTPResponse) throws -> T {
            try WireJSON.decoder().decode(T.self, from: Data(buffer: res.body))
        }

        func subscribe(_ app: Application, token: String, key: String = "flight-1", _ body: SubscriptionRequest? = nil)
            async throws -> SubscriptionResponse {
            let res = try await Self.send(app, .PUT, "v1/subscriptions/\(key)", token: token, body: body ?? request())
            #expect(res.status == .ok)
            return try Self.decode(SubscriptionResponse.self, res)
        }

        func snapshot(_ app: Application, _ id: String, token: String) async throws -> SnapshotResponse {
            let res = try await Self.send(app, .GET, "v1/subscriptions/\(id)/snapshot", token: token)
            #expect(res.status == .ok)
            return try Self.decode(SnapshotResponse.self, res)
        }

        func changes(_ app: Application, _ id: String, after: UInt64, token: String, query: String = "&inline=1")
            async throws -> ChangesResponse {
            let res = try await Self.send(app, .GET, "v1/changes?subscription=\(id)&after=\(after)\(query)", token: token)
            #expect(res.status == .ok)
            return try Self.decode(ChangesResponse.self, res)
        }

        /// The data a flight starts with: weather at NWWW, a runway closure at NWWW, two NZZO NOTAMs (one on the
        /// route, one far), a NOTAM at NZAA, a SIGMET on the route.
        func seed(_ app: Application) async throws -> [UInt64] {
            let t = clock.now
            return try await SubData.write(app, [
                SubData.metar("NWWW", at: t - 1800, ceiling: 2000),
                DatabaseTests.HousekeepingTests.taf("NWWW", issued: t - 3600),
                SubData.notam(1, at: "NWWW", qCode: "QMRLC", published: t - 7200),
                SubData.notam(10, at: "NZZO", fir: "NZZO", scope: "E", lat: -20, lon: 172, radius: 20, published: t - 7200),
                SubData.notam(11, at: "NZZO", fir: "NZZO", scope: "E", lat: -40, lon: 175, radius: 20, published: t - 7200),
                SubData.notam(20, at: "NZAA", fir: "NZZC", published: t - 7200),
                SubData.sigmet("NFFF-1-a", fir: "NFFF", lat: -20, lon: 170, at: t - 600),
            ], now: clock.function)
        }

        @Test func `Subscribe, snapshot, then changes bring a client exactly to the new state`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                let ids = try await seed(app)
                let sub = try await subscribe(app, token: token)
                #expect(sub.snapshotRequired && sub.lastSeq == 0)

                let first = try await snapshot(app, sub.subscriptionID, token: token)
                #expect(first.lastSeq == 0)
                #expect(first.metars.map(\.station) == ["NWWW"] && first.tafs.count == 1)
                #expect(Set(first.notams.map(\.id.number)) == [1, 10])  // NZZO far filtered, NZAA not watched
                #expect(first.sigmets.map(\.id) == ["NFFF-1-a"])
                #expect(first.inventory.count == 3)
                #expect(first.weatherCoverage.keys.sorted() == ["NFFN", "NWWW"])
                #expect(first.notamCoverage.keys.sorted() == ["NFFN", "NWWW", "NZZO"])

                // In flight: a METAR below the limit, a last-minute NOTAM, a NOTAMR replacing the closure, a NOTAM
                // elsewhere, the new NOTAM withdrawn, the SIGMET cancelled.
                clock.advance(900)
                let t = clock.now
                try await SubData.write(app, [SubData.metar("NWWW", at: t, ceiling: 300)], now: clock.function)
                let n2 = try await SubData.write(app, [SubData.notam(2, at: "NWWW", published: t)], now: clock.function)
                let n3 = try await SubData.write(app, [SubData.notam(3, at: "NWWW", type: "R", references: 1, published: t)],
                                                 now: clock.function)
                try await SubData.end(app, [ids[2]], status: "superseded", now: clock.function)
                try await SubData.write(app, [SubData.notam(21, at: "NZAA", published: t)], now: clock.function)
                try await SubData.end(app, n2, status: "cancelled", now: clock.function)
                try await SubData.end(app, [ids[6]], status: "cancelled", now: clock.function)

                let delta = try await changes(app, sub.subscriptionID, after: 0, token: token, query: "&inline=1&inventory=1")
                // NOTAM 2 was published and withdrawn before the pull: one product state, so only the withdrawal;
                // the end of NOTAM 1 is said by the NOTAMR.
                #expect(delta.lastSeq == 4)
                #expect(!delta.more)
                #expect(delta.events.map(\.seq) == [1, 2, 3, 4])
                #expect(delta.events.map(\.action) == ["new", "replace", "cancel", "cancel"])
                let metar = delta.events[0]
                #expect(metar.kind == "metar" && metar.significance == .caution)
                if case .metar(let m)? = metar.item { #expect(m.station == "NWWW") } else { Issue.record("no METAR item") }
                let replace = delta.events[1]
                #expect(replace.ref == "A0001/26" && replace.icao == "NWWW" && replace.lastMinute)
                if case .notam(let n)? = replace.item { #expect(n.id.number == 3) } else { Issue.record("no NOTAMR item") }
                #expect(delta.events[2].ref == "A0002/26" && delta.events[2].item == nil)
                #expect(delta.events[3].kind == "sigmet" && delta.events[3].ref == "NFFF-1-a")

                var client = ClientState(first)
                for e in delta.events { client.apply(e) }
                let second = try await snapshot(app, sub.subscriptionID, token: token)
                #expect(second.lastSeq == 4)
                #expect(client.inventory == second.inventory)
                #expect(delta.inventory == second.inventory)
                #expect(Set(second.notams.map(\.id.number)) == [3, 10])
                // A retry within the minute gets the same bytes: 304 on the ETag.
                clock.advance(20)
                let again = try await Self.send(app, .GET, "v1/subscriptions/\(sub.subscriptionID)/snapshot", token: token)
                let etag = try #require(again.headers.first(name: .eTag))
                var revalidated: TestingHTTPResponse?
                try await app.testing().test(.GET, "v1/subscriptions/\(sub.subscriptionID)/snapshot",
                                             headers: ["Authorization": "Bearer \(token)", "If-None-Match": etag]) { revalidated = $0 }
                #expect(revalidated?.status == .notModified)
                _ = n3

                // Without inline the events are hints; an empty delta is tiny.
                let hints = try await changes(app, sub.subscriptionID, after: 0, token: token, query: "")
                #expect(hints.events.allSatisfy { $0.item == nil })
                let empty = try await Self.send(app, .GET, "v1/changes?subscription=\(sub.subscriptionID)&after=4&inline=1",
                                                token: token)
                #expect(empty.body.readableBytes < 80)
            }
        }

        @Test func `The matcher numbers events per subscription without gaps and skips what is not watched`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, other) = try await prepare(app)
                _ = try await seed(app)
                let a = try await subscribe(app, token: token)
                let b = try await subscribe(app, token: other, request(airports: ["NZAA"], firs: [], route: [[-37, 174], [-33, 151]]))
                clock.advance(600)
                let t = clock.now
                try await SubData.write(app, [SubData.notam(22, at: "NZAA", published: t),
                                              SubData.metar("NWWW", at: t, ceiling: 2500),
                                              SubData.notam(4, at: "NWWW", qCode: "QFALC", published: t - 99999)],
                                        now: clock.function)
                // Expiry is not an event.
                try await SubData.end(app, [try #require(try await SubData.write(app, [SubData.notam(5, at: "NWWW", published: t)],
                                                                                 now: clock.function).first)],
                                      status: "expired", now: clock.function)
                // NOTAM 5 was expired before anybody read: no event for it.
                let ea = try await changes(app, a.subscriptionID, after: 0, token: token)
                #expect(ea.events.map(\.seq) == [1, 2])
                #expect(ea.events.map(\.kind) == ["metar", "notam"])
                #expect(ea.events[0].significance == .info)
                #expect(ea.events[1].significance == .critical && !ea.events[1].lastMinute)
                let eb = try await changes(app, b.subscriptionID, after: 0, token: other)
                #expect(eb.events.map(\.seq) == [1])
                #expect(eb.events[0].ref == "A0022/26")

                // Another device's subscription is not found; unknown and ahead sequences are refused.
                #expect(try await Self.send(app, .GET, "v1/changes?subscription=\(a.subscriptionID)&after=0", token: other).status == .notFound)
                #expect(try await Self.send(app, .GET, "v1/subscriptions/\(a.subscriptionID)/snapshot", token: other).status == .notFound)
                let ahead = try await Self.send(app, .GET, "v1/changes?subscription=\(a.subscriptionID)&after=9", token: token)
                #expect(ahead.status == .conflict)
                #expect(try await Self.send(app, .GET, "v1/changes?subscription=nope&after=0", token: token).status == .badRequest)
            }
        }

        @Test func `A repeated PUT changes nothing; a changed scope sends what entered and left`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                _ = try await seed(app)
                let sub = try await subscribe(app, token: token)
                let first = try await snapshot(app, sub.subscriptionID, token: token)
                let again = try await subscribe(app, token: token)
                #expect(again.subscriptionID == sub.subscriptionID && again.lastSeq == 0 && !again.snapshotRequired)

                // Route moved south of the NZZO NOTAM and the SIGMET, NZAA added, NFFN dropped.
                var moved = request(airports: ["NWWW", "NZAA"], route: [[-30, 166], [-38, 176]])
                moved.packageCreatedAt = first.asOf
                let changed = try await subscribe(app, token: token, moved)
                #expect(!changed.snapshotRequired)
                let delta = try await changes(app, sub.subscriptionID, after: 0, token: token)
                #expect(delta.lastSeq == changed.lastSeq)
                let summary = Set(delta.events.map { "\($0.action) \($0.kind) \($0.ref ?? "")" })
                #expect(summary == ["remove metar NFFN", "remove taf NFFN", "remove notam A0010/26",
                                    "remove sigmet NFFF-1-a", "new notam A0011/26", "new notam A0020/26"])
                var client = ClientState(first)
                for e in delta.events { client.apply(e) }
                #expect(client.inventory == (try await snapshot(app, sub.subscriptionID, token: token)).inventory)
            }
        }

        @Test func `An operator subscription gets events from the same matcher and is invisible to devices`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                let sql = app.db as! any SQLDatabase
                let id = UUID()
                try await sql.raw("""
                    INSERT INTO subscription (id, owner_kind, owner_ref, flight_key, airports, firs, products, valid_until,
                      created_at, updated_at)
                    VALUES (\(bind: id), 'operator', 'watch-nwww', 'watch', '["NWWW"]', '[]', '["notam"]',
                      \(bind: clock.now + 3600), \(bind: clock.now), \(bind: clock.now))
                    """).run()
                // A non-device owner must name itself.
                await #expect(throws: (any Error).self) {
                    try await sql.raw("""
                        INSERT INTO subscription (id, owner_kind, flight_key, airports, firs, products, valid_until,
                          created_at, updated_at)
                        VALUES (\(bind: UUID()), 'operator', 'x', '[]', '[]', '[]', \(bind: clock.now), \(bind: clock.now),
                          \(bind: clock.now))
                        """).run()
                }
                try await SubscriptionStore.withLock(app.db, now: clock.function, hub: nil) { _ in }  // matcher starts here
                try await SubData.write(app, [SubData.notam(8, at: "NWWW", published: clock.now)], now: clock.function)
                try await SubscriptionStore.withLock(app.db, now: clock.function, hub: nil) { _ in }
                let record = try #require(try await SubscriptionStore.find(id: id, sql))
                #expect(record.ownerKind == "operator" && record.ownerRef == "watch-nwww" && record.lastSeq == 1)
                let res = try await Self.send(app, .GET, "v1/changes?subscription=\(id.uuidString)&after=0", token: token)
                #expect(res.status == .notFound)
            }
        }

        @Test func `Long gaps page at 300 events`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                let sub = try await subscribe(app, token: token)
                try await SubData.write(app, (100 ..< 405).map { SubData.notam($0, at: "NWWW", published: clock.now) },
                                        now: clock.function)
                let page = try await changes(app, sub.subscriptionID, after: 0, token: token)
                #expect(page.more && page.events.count == 300 && page.lastSeq == 300)
                let rest = try await changes(app, sub.subscriptionID, after: page.lastSeq, token: token, query: "&inline=1&inventory=1")
                #expect(!rest.more && rest.events.count == 5 && rest.lastSeq == 305)
                #expect(rest.inventory?.count == 305)
            }
        }

        @Test func `Expiry is announced once; purges raise the horizon and delete old subscriptions`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                let sub = try await subscribe(app, token: token, request(validFor: 60 * 3600))
                try await SubData.write(app, [SubData.notam(7, at: "NWWW", published: clock.now)], now: clock.function)
                #expect(try await changes(app, sub.subscriptionID, after: 0, token: token).lastSeq == 1)
                let housekeeping = Housekeeping(database: app.db, services: app.hub, logger: Logger(label: "test"))

                clock.advance(49 * 3600)
                _ = try await housekeeping.purgeSubscriptions(now: clock.now)
                let gone = try await Self.send(app, .GET, "v1/changes?subscription=\(sub.subscriptionID)&after=0", token: token)
                #expect(gone.status == .gone)
                #expect(try await changes(app, sub.subscriptionID, after: 1, token: token).events.isEmpty)

                clock.advance(12 * 3600)  // past validUntil
                let expired = try await changes(app, sub.subscriptionID, after: 1, token: token)
                #expect(expired.events.map(\.kind) == ["subscription.expired"])
                #expect(try await changes(app, sub.subscriptionID, after: 2, token: token).events.isEmpty)
                // A PUT revives it and asks for a snapshot.
                let revived = try await subscribe(app, token: token, request(validFor: 3600))
                #expect(revived.snapshotRequired && revived.lastSeq == 2)

                clock.advance(8 * 3600)
                let purged = try await housekeeping.purgeSubscriptions(now: clock.now)
                #expect(purged.subscriptions == 1)
                #expect(try await Self.send(app, .GET, "v1/changes?subscription=\(sub.subscriptionID)&after=2", token: token).status == .notFound)
            }
        }

        @Test func `PUT validation and DELETE`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                var bad = request()
                bad.validUntil = clock.now - 1
                #expect(try await Self.send(app, .PUT, "v1/subscriptions/k1", token: token, body: bad).status == .badRequest)
                bad = request(airports: ["NWWW", "bad!"])
                #expect(try await Self.send(app, .PUT, "v1/subscriptions/k1", token: token, body: bad).status == .badRequest)
                bad = request()
                bad.corridor = CorridorSpec(polyline: Self.route, encoded: "_p~iF~ps|U", halfWidthNM: 100)
                #expect(try await Self.send(app, .PUT, "v1/subscriptions/k1", token: token, body: bad).status == .badRequest)
                bad = request()
                bad.products = ["metar", "pirep"]
                #expect(try await Self.send(app, .PUT, "v1/subscriptions/k1", token: token, body: bad).status == .badRequest)
                #expect(try await Self.send(app, .PUT, "v1/subscriptions/bad%20key", token: token, body: request()).status == .badRequest)

                var encoded = request()
                encoded.corridor = CorridorSpec(encoded: Corridor.encode(Self.route.map { GeoPoint(lat: $0[0], lon: $0[1]) }),
                                                halfWidthNM: 150)
                let sub = try await subscribe(app, token: token, key: "k1", encoded)
                // The same corridor sent as a polyline is the same scope.
                #expect(try await subscribe(app, token: token, key: "k1").lastSeq == sub.lastSeq)
                #expect(try await Self.send(app, .DELETE, "v1/subscriptions/k1", token: token).status == .noContent)
                #expect(try await Self.send(app, .DELETE, "v1/subscriptions/k1", token: token).status == .noContent)
                #expect(try await Self.send(app, .GET, "v1/subscriptions/\(sub.subscriptionID)/snapshot", token: token).status == .notFound)
            }
        }

        @Test func `NOTAM corridor filter on /v1/notams, with the corridor in the cursor`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                let (token, _) = try await prepare(app)
                _ = try await seed(app)
                let corridor = Corridor.encode(Self.route.map { GeoPoint(lat: $0[0], lon: $0[1]) })
                func get(_ query: String) async throws -> NotamsResponse {
                    let res = try await Self.send(app, .GET, "v1/notams?locations=NWWW&firs=NZZO\(query)", token: token)
                    #expect(res.status == .ok)
                    return try Self.decode(NotamsResponse.self, res)
                }
                #expect(Set(try await get("").notams.map(\.id.number)) == [1, 10, 11])
                let filtered = try await get("&corridor=\(corridor)&halfWidthNM=150")
                #expect(Set(filtered.notams.map(\.id.number)) == [1, 10])
                // Same corridor: a delta; the far NOTAM changing is reported removed (outside the filter).
                try await SubData.write(app, [SubData.notam(11, at: "NZZO", fir: "NZZO", scope: "E", lat: -41, lon: 175,
                                                            radius: 20, published: clock.now)], now: clock.function)
                let delta = try await get("&corridor=\(corridor)&halfWidthNM=150&cursor=\(filtered.cursor)")
                #expect(!delta.fullReload && delta.notams.isEmpty && delta.removed.map(\.id.number) == [11])
                // Another half-width: full reload.
                let other = try await get("&corridor=\(corridor)&halfWidthNM=200&cursor=\(filtered.cursor)")
                #expect(other.fullReload)
                // A cursor without a corridor stays readable and asks for a reload when one is added.
                let plain = try await get("")
                #expect(try await get("&corridor=\(corridor)&cursor=\(plain.cursor)").fullReload)
                #expect(NotamCursor(plain.cursor)?.corridor == "")
            }
        }
    }
}
