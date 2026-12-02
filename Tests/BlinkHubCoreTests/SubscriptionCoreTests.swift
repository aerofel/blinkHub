import BlinkHubCore
import Foundation
import Testing

/// Builders for the subscription tests.
enum SubFixture {
    static let t0 = Date(timeIntervalSince1970: 1_796_109_300)  // 2026-12-01T07:15:00Z
    static let source = SourceInfo(provider: "faa-nms", fetchedAt: t0)

    static func notam(_ location: String, number: Int = 1, fir: String? = nil, scope: String? = "A",
                      lat: Double? = nil, lon: Double? = nil, radius: Int? = nil, action: String = "new") -> Notam {
        Notam(id: NotamID(series: "A", number: number, year: 2026), location: location, action: action,
              references: nil, qCode: "QMRLC", validFrom: t0, validTo: nil, isPermanent: true, isEstimatedEnd: false,
              schedule: nil, publishedAt: t0, raw: "A\(number)/26 NOTAMN", source: source, fir: fir,
              q: NotamQ(scope: scope, lat: lat, lon: lon, radiusNM: radius))
    }

    static func sigmet(fir: String, ring: [[Double]]?) -> Sigmet {
        Sigmet(id: "\(fir)-1-a", fir: fir, sequence: "1", phenomenon: "EMBD TS",
               area: ring.map { .polygon($0) } ?? .undrawn("OBS W OF E160"), baseFL: nil, topFL: 450,
               validFrom: t0, validTo: t0 + 4 * 3600, movement: nil, isCancelled: false, raw: "SIGMET",
               source: SourceInfo(provider: "noaa", fetchedAt: t0))
    }

    static func advisory(position: [Double]?, isTest: Bool = false, type: String = "vaa") -> Advisory {
        Advisory(id: "ADV-\(type)", type: type, centre: "DARWIN", issuer: "ADRM", header: "FVAU02", subject: "X",
                 advisoryNumber: nil, issuedAt: t0, position: position, region: nil, areas: [], track: [],
                 movement: nil, intensityChange: nil, pressureHPa: nil, maxWindKt: nil, remarks: nil, nextAt: nil,
                 validTo: t0 + 6 * 3600, isTest: isTest, isFinal: false, raw: "VA ADVISORY",
                 source: SourceInfo(provider: "noaa-tg", fetchedAt: t0))
    }

    /// Along the equator from 150° E to 170° E: a point at latitude φ is φ × 60.04 NM from it.
    static let equator = Corridor(polyline: [GeoPoint(lat: 0, lon: 150), GeoPoint(lat: 0, lon: 170)])

    static func scope(airports: [String] = ["NWWW"], firs: [String] = ["NZZO"], corridor: Corridor? = equator,
                      halfWidth: Int = 300, products: [String] = SubscriptionScope.allProducts) -> SubscriptionScope {
        SubscriptionScope(airports: airports, firs: firs, corridor: corridor, halfWidthNM: halfWidth, products: products)
    }
}

struct SubscriptionScopeTests {
    struct NotamCase: Sendable, CustomTestStringConvertible {
        var name: String
        var notam: Notam
        var corridor: Bool
        var expected: Bool
        var testDescription: String { name }
    }

    static let notamCases: [NotamCase] = [
        .init(name: "aerodrome, far from the route", notam: SubFixture.notam("NWWW", lat: -22, lon: 166), corridor: true, expected: true),
        .init(name: "other aerodrome", notam: SubFixture.notam("NFFN"), corridor: true, expected: false),
        .init(name: "FIR item A near the route", notam: SubFixture.notam("NZZO", lat: 2, lon: 160, radius: 10), corridor: true, expected: true),
        .init(name: "FIR item A far from the route", notam: SubFixture.notam("NZZO", lat: -40, lon: 175, radius: 10), corridor: true, expected: false),
        .init(name: "FIR item A far, no corridor", notam: SubFixture.notam("NZZO", lat: -40, lon: 175, radius: 10), corridor: false, expected: true),
        .init(name: "FIR item A without footprint", notam: SubFixture.notam("NZZO"), corridor: true, expected: true),
        .init(name: "Q-line FIR with scope E", notam: SubFixture.notam("NZAA", fir: "NZZO", scope: "E", lat: 1, lon: 155), corridor: true, expected: true),
        .init(name: "Q-line FIR with scope AW", notam: SubFixture.notam("NZAA", fir: "NZZO", scope: "AW", lat: 1, lon: 155), corridor: true, expected: true),
        .init(name: "Q-line FIR with scope A only", notam: SubFixture.notam("NZAA", fir: "NZZO", scope: "A", lat: 1, lon: 155), corridor: true, expected: false),
        .init(name: "radius out (5.5° off, r 0)", notam: SubFixture.notam("NZZO", lat: 5.5, lon: 160, radius: 0), corridor: true, expected: false),
        .init(name: "radius widens (5.5° off, r 50)", notam: SubFixture.notam("NZZO", lat: 5.5, lon: 160, radius: 50), corridor: true, expected: true),
    ]

    @Test(arguments: notamCases)
    func `NOTAM matching by aerodrome, FIR and corridor`(_ c: NotamCase) {
        let scope = SubFixture.scope(corridor: c.corridor ? SubFixture.equator : nil)
        #expect(scope.matches(notam: c.notam) == c.expected)
    }

    @Test func `A provider polygon decides over the Q-line circle`() {
        let scope = SubFixture.scope()
        let far = SubFixture.notam("NZZO", lat: 1, lon: 160, radius: 5)  // the circle is near the route
        let away = GeoPolygon(ring: [GeoPoint(lat: -30, lon: 160), GeoPoint(lat: -30, lon: 162), GeoPoint(lat: -32, lon: 161)])
        let across = GeoPolygon(ring: [GeoPoint(lat: -1, lon: 160), GeoPoint(lat: 1, lon: 160), GeoPoint(lat: 1, lon: 161)])
        #expect(!scope.matches(notam: far, polygons: [away]))
        #expect(scope.matches(notam: far, polygons: [away, across]))
    }

    @Test func `The corridor filter works across the antimeridian`() {
        let corridor = Corridor(polyline: [GeoPoint(lat: 0, lon: 170), GeoPoint(lat: 0, lon: -170)])
        let scope = SubFixture.scope(corridor: corridor)
        #expect(scope.matches(notam: SubFixture.notam("NZZO", lat: 2, lon: 180, radius: 0)))
        #expect(!scope.matches(notam: SubFixture.notam("NZZO", lat: 2, lon: 0, radius: 0)))
    }

    @Test func `Products not subscribed never match`() {
        let scope = SubFixture.scope(products: ["metar"])
        #expect(scope.matches(station: "NWWW", kind: "metar"))
        #expect(!scope.matches(station: "NWWW", kind: "taf"))
        #expect(!scope.matches(station: "NFFN", kind: "metar"))
        #expect(!scope.matches(notam: SubFixture.notam("NWWW")))
        #expect(!scope.matches(advisory: SubFixture.advisory(position: [0, 160])))
    }

    @Test func `SIGMETs by corridor, or by FIR when undrawn or without a corridor`() {
        let near = SubFixture.sigmet(fir: "AYPM", ring: [[-1, 158], [1, 158], [1, 160]])
        let far = SubFixture.sigmet(fir: "NZZO", ring: [[-40, 170], [-41, 170], [-41, 172]])
        let undrawnListed = SubFixture.sigmet(fir: "NZZO", ring: nil)
        let undrawnOther = SubFixture.sigmet(fir: "YBBB", ring: nil)
        let scope = SubFixture.scope()
        #expect(scope.matches(sigmet: near))
        #expect(!scope.matches(sigmet: far))
        #expect(scope.matches(sigmet: undrawnListed))
        #expect(!scope.matches(sigmet: undrawnOther))
        let noCorridor = SubFixture.scope(corridor: nil)
        #expect(noCorridor.matches(sigmet: far))
        #expect(!noCorridor.matches(sigmet: near))
    }

    @Test func `Advisories by corridor; test messages never`() {
        let scope = SubFixture.scope()
        #expect(scope.matches(advisory: SubFixture.advisory(position: [2, 160])))
        #expect(!scope.matches(advisory: SubFixture.advisory(position: [-30, 160])))
        #expect(!scope.matches(advisory: SubFixture.advisory(position: [2, 160], isTest: true)))
        #expect(SubFixture.scope(corridor: nil).matches(advisory: SubFixture.advisory(position: [-30, 160])))
        #expect(!SubFixture.scope(products: ["vaa"]).matches(advisory: SubFixture.advisory(position: [2, 160], type: "tca")))
    }

    @Test func `NOTAM lookup indicators are the airports, then the other FIRs`() {
        let scope = SubFixture.scope(airports: ["NWWW", "NZZO"], firs: ["NZZO", "NFFF"])
        #expect(scope.notamLocations == ["NWWW", "NZZO", "NFFF"])
    }
}

struct SignificanceTests {
    @Test(arguments: [
        ("QMRLC", nil, Significance.critical),
        ("QFALC", nil, .critical),
        ("QMRXX", "RWY 03/21 CLSD DUE WIP", .critical),
        ("QFAXX", "AD CLOSED TO ALL TFC", .critical),
        ("QMRXX", "RWY 03/21 GROOVING", .caution),
        ("QMXLC", "TWY B CLSD", .caution),
        ("QFALT", nil, .caution),
        (nil, "AD CLSD", .caution),
    ] as [(String?, String?, Significance)])
    func `NOTAM closures are critical`(_ q: String?, _ text: String?, _ expected: Significance) {
        #expect(Significance.notam(qCode: q, textE: text, isCancel: false) == expected)
    }

    @Test func `A NOTAMC is caution, even for a closure`() {
        #expect(Significance.notam(qCode: "QMRLC", textE: nil, isCancel: true) == .caution)
    }

    static let limits = WeatherLimits(minCeilingFt: 400, minVisibilityM: 1500)

    @Test(arguments: [
        (WeatherValues(ceilingFt: 1000, visibilityM: 9999), WeatherValues(ceilingFt: 300, visibilityM: 9999), Significance.caution),
        (WeatherValues(ceilingFt: 300, visibilityM: 9999), WeatherValues(ceilingFt: 1000, visibilityM: 9999), .caution),
        (WeatherValues(ceilingFt: 300, visibilityM: 9999), WeatherValues(ceilingFt: 200, visibilityM: 9999), .info),
        (WeatherValues(ceilingFt: nil, visibilityM: 5000), WeatherValues(ceilingFt: nil, visibilityM: 800), .caution),
        (WeatherValues(ceilingFt: nil, visibilityM: 800), WeatherValues(ceilingFt: nil, visibilityM: nil), .caution),
        (WeatherValues(ceilingFt: 2000, visibilityM: 9999), WeatherValues(ceilingFt: 1500, visibilityM: 8000), .info),
    ] as [(WeatherValues, WeatherValues, Significance)])
    func `METAR and TAF are caution when a limit is crossed either way`(_ old: WeatherValues, _ new: WeatherValues,
                                                                        _ expected: Significance) {
        #expect(Significance.weather(previous: old, current: new, limits: Self.limits) == expected)
    }

    @Test func `A first report counts as crossing only when below`() {
        #expect(Significance.weather(previous: nil, current: WeatherValues(ceilingFt: 200, visibilityM: 9999),
                                     limits: Self.limits) == .caution)
        #expect(Significance.weather(previous: nil, current: WeatherValues(ceilingFt: 2000, visibilityM: 9999),
                                     limits: Self.limits) == .info)
    }

    @Test func `Without limits weather is info`() {
        #expect(Significance.weather(previous: WeatherValues(ceilingFt: 2000, visibilityM: 9999),
                                     current: WeatherValues(ceilingFt: 100, visibilityM: 100), limits: nil) == .info)
    }

    @Test func `Last-minute is published after the package`() {
        let t = SubFixture.t0
        #expect(Significance.isLastMinute(publishedAt: t + 1, packageCreatedAt: t))
        #expect(!Significance.isLastMinute(publishedAt: t, packageCreatedAt: t))
        #expect(!Significance.isLastMinute(publishedAt: t, packageCreatedAt: nil))
    }
}

struct EventContractTests {
    static func event(_ seq: UInt64, _ kind: String, _ icao: String?, _ ref: String?, _ action: String,
                      item: EventItem? = nil) -> Event {
        Event(seq: seq, eventID: "e\(seq)", kind: kind, icao: icao, ref: ref, action: action, issuedAt: nil,
              sentAt: SubFixture.t0, significance: .info, lastMinute: false, item: item)
    }

    @Test func `An event round-trips with its item typed by kind`() throws {
        let notam = SubFixture.notam("NWWW")
        let e = Self.event(3, "notam", "NWWW", "A0001/26", "new", item: .notam(notam))
        let data = try WireJSON.encoder().encode(e)
        let back = try WireJSON.decoder().decode(Event.self, from: data)
        #expect(back == e)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("issuedAt"))
        let bare = try WireJSON.decoder().decode(Event.self, from: try WireJSON.encoder().encode(Self.event(4, "sigmet", nil, "X", "cancel")))
        #expect(bare.item == nil && bare.icao == nil)
    }

    @Test func `Coalescing keeps the last event per item`() {
        let entries: [EventCoalescing.Entry] = [
            .init(event: Self.event(1, "notam", "NWWW", "A0001/26", "new")),
            .init(event: Self.event(2, "notam", "NWWW", "A0002/26", "new")),
            .init(event: Self.event(3, "notam", "NWWW", "A0001/26", "cancel")),
            .init(event: Self.event(4, "sigmet", nil, "S1", "new")),
            .init(event: Self.event(5, "sigmet", nil, "S1", "new")),
            .init(event: Self.event(6, "notam", "NWWW", "A0002/26", "replace"), heldRef: "A0003/26"),
            .init(event: Self.event(7, "notam", "NWWW", "A0003/26", "remove")),
        ]
        // 1 decided by 3; 2 by 6; 4 by 5; 6 still drops A0002 although 7 removes what it holds.
        #expect(EventCoalescing.coalesce(entries).map(\.seq) == [3, 5, 6, 7])
    }

    @Test func `Coalescing keeps one METAR and two TAFs per station`() {
        let entries = (1 ... 4).map { EventCoalescing.Entry(event: Self.event(UInt64($0), "metar", "NWWW", "NWWW", "new")) }
            + (5 ... 7).map { EventCoalescing.Entry(event: Self.event(UInt64($0), "taf", "NWWW", "NWWW", "new")) }
            + [.init(event: Self.event(8, "metar", "NFFN", "NFFN", "new")),
               .init(event: Self.event(9, "subscription.expired", nil, nil, "cancel"))]
        #expect(EventCoalescing.coalesce(entries).map(\.seq) == [4, 6, 7, 8, 9])
    }

    @Test func `Inventory keys sort by bytes`() {
        #expect(Inventory.key(notam: SubFixture.notam("NWWW", number: 37)) == "notam|NWWW|A0037/26")
        #expect(Inventory.canonicalText(["vaa|b", "notam|Z", "notam|A"]) == "notam|A\nnotam|Z\nvaa|b")
    }
}
