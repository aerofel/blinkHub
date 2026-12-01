import BlinkHubCore
import Foundation
import Testing

struct GeoTests {
    struct DistanceCase: Sendable, CustomTestStringConvertible {
        var name: String
        var a: GeoPoint
        var b: GeoPoint
        /// Central angle in radians, from an independent reference.
        var angle: Double
        var testDescription: String { name }
    }

    static let distances: [DistanceCase] = [
        // Rosetta Code haversine example: 2887.2599506 km with R = 6372.8 km.
        .init(name: "Nashville to Los Angeles", a: .init(lat: 36.12, lon: -86.67), b: .init(lat: 33.94, lon: -118.40),
              angle: 2887.2599506071106 / 6372.8),
        .init(name: "quarter meridian", a: .init(lat: 0, lon: 0), b: .init(lat: 90, lon: 0), angle: .pi / 2),
        .init(name: "quarter equator", a: .init(lat: 0, lon: 0), b: .init(lat: 0, lon: 90), angle: .pi / 2),
        .init(name: "across the antimeridian", a: .init(lat: 0, lon: 179), b: .init(lat: 0, lon: -179),
              angle: 2 * .pi / 180),
        .init(name: "antipodes", a: .init(lat: 10, lon: 20), b: .init(lat: -10, lon: -160), angle: .pi),
    ]

    @Test(arguments: distances)
    func `Great-circle distance is within 0.1 percent of the reference`(_ c: DistanceCase) {
        let got = GreatCircle.centralAngle(c.a, c.b)
        #expect(abs(got - c.angle) / c.angle < 0.001)
    }

    @Test func `Cross-track distance from a point one degree off the equator`() {
        let d = GreatCircle.crossTrackNM(.init(lat: 1, lon: 0), from: .init(lat: 0, lon: -10), to: .init(lat: 0, lon: 10))
        #expect(abs(d - GreatCircle.earthRadiusNM * .pi / 180) < 0.01)
        // Beyond the end of the arc the distance is to the nearer end.
        let beyond = GreatCircle.distanceToArcNM(.init(lat: 0, lon: 12), from: .init(lat: 0, lon: -10),
                                                 to: .init(lat: 0, lon: 10))
        #expect(abs(beyond - 2 * GreatCircle.earthRadiusNM * .pi / 180) < 0.01)
    }

    @Test func `Longitudes are normalised into -180 to 180`() {
        #expect(GeoPoint(lat: 0, lon: 182.7).lon.isApproximately(-177.3))
        #expect(GeoPoint(lat: 0, lon: -190).lon.isApproximately(170))
        #expect(GeoPoint(lat: 0, lon: 180).lon == 180)
    }

    @Test func `Bounding box of a shape across 180 degrees wraps`() throws {
        let box = try #require(BoundingBox(points: [.init(lat: -20, lon: 178), .init(lat: -24, lon: -178),
                                                    .init(lat: -22, lon: 179)]))
        #expect(box.wraps)
        #expect(box.minLon == 178 && box.maxLon == -178)
        #expect(box.contains(.init(lat: -22, lon: 180)))
        #expect(!box.contains(.init(lat: -22, lon: 0)))
        let plain = try #require(BoundingBox(points: [.init(lat: 1, lon: 10), .init(lat: 2, lon: 20)]))
        #expect(!plain.wraps)
    }

    static let acrossDateLine = GeoPolygon(ring: [.init(lat: -20, lon: 178), .init(lat: -20, lon: -178),
                                                  .init(lat: -24, lon: -178), .init(lat: -24, lon: 178)])
    static let northCap = GeoPolygon(ring: [.init(lat: 80, lon: 0), .init(lat: 80, lon: 90), .init(lat: 80, lon: 180),
                                            .init(lat: 80, lon: -90)])

    @Test(arguments: [
        (GeoPoint(lat: -22, lon: 180), true), (GeoPoint(lat: -22, lon: -179), true), (GeoPoint(lat: -22, lon: 179), true),
        (GeoPoint(lat: -22, lon: 170), false), (GeoPoint(lat: -19, lon: 179), false),
    ])
    func `Point in a polygon across 180 degrees`(_ point: GeoPoint, _ inside: Bool) {
        #expect(Self.acrossDateLine.contains(point) == inside)
    }

    @Test(arguments: [(GeoPoint(lat: 89, lon: 45), true), (GeoPoint(lat: 85, lon: -135), true),
                      (GeoPoint(lat: 70, lon: 0), false)])
    func `Point in a polygon around the pole`(_ point: GeoPoint, _ inside: Bool) {
        #expect(Self.northCap.contains(point) == inside)
    }

    struct CorridorCase: Sendable, CustomTestStringConvertible {
        var name: String
        var route: [GeoPoint]
        var polygon: GeoPolygon
        var halfWidth: Double
        var expected: Bool
        var testDescription: String { name }
    }

    /// A 1° x 2° box whose southern edge is `nm` north of the equator, between 4°E and 6°E.
    static func box(northOfEquator nm: Double) -> GeoPolygon {
        let lat = nm / GreatCircle.earthRadiusNM * 180 / .pi
        return GeoPolygon(ring: [.init(lat: lat, lon: 4), .init(lat: lat, lon: 6), .init(lat: lat + 1, lon: 6),
                                 .init(lat: lat + 1, lon: 4)])
    }

    static let equatorRoute = [GeoPoint(lat: 0, lon: 0), GeoPoint(lat: 0, lon: 10)]

    static let corridorCases: [CorridorCase] = [
        .init(name: "route across 180 near a polygon across 180", route: [.init(lat: -18, lon: 175), .init(lat: -18, lon: -175)],
              polygon: acrossDateLine, halfWidth: 300, expected: true),
        .init(name: "route across 180 far from the polygon", route: [.init(lat: 10, lon: 175), .init(lat: 10, lon: -175)],
              polygon: acrossDateLine, halfWidth: 300, expected: false),
        .init(name: "polygon entirely inside the corridor", route: equatorRoute,
              polygon: GeoPolygon(ring: [.init(lat: 0.5, lon: 4), .init(lat: 0.5, lon: 5), .init(lat: 1, lon: 5)]),
              halfWidth: 300, expected: true),
        .init(name: "route crossing the polygon", route: equatorRoute,
              polygon: GeoPolygon(ring: [.init(lat: -2, lon: 4), .init(lat: -2, lon: 5), .init(lat: 2, lon: 5),
                                         .init(lat: 2, lon: 4)]),
              halfWidth: 10, expected: true),
        .init(name: "route inside a large polygon", route: [.init(lat: 0, lon: 4.5), .init(lat: 0, lon: 5.5)],
              polygon: GeoPolygon(ring: [.init(lat: -10, lon: 0), .init(lat: -10, lon: 10), .init(lat: 10, lon: 10),
                                         .init(lat: 10, lon: 0)]),
              halfWidth: 1, expected: true),
        .init(name: "just inside the half-width", route: equatorRoute, polygon: box(northOfEquator: 299),
              halfWidth: 300, expected: true),
        .init(name: "just outside the half-width", route: equatorRoute, polygon: box(northOfEquator: 301),
              halfWidth: 300, expected: false),
        .init(name: "polar route", route: [.init(lat: 70, lon: 0), .init(lat: 70, lon: 180)], polygon: northCap,
              halfWidth: 50, expected: true),
    ]

    @Test(arguments: corridorCases)
    func `Corridor intersection`(_ c: CorridorCase) {
        #expect(Corridor(polyline: c.route).intersects(polygon: c.polygon, within: c.halfWidth) == c.expected)
    }

    @Test func `Encoded polyline decodes Google's reference example`() throws {
        let corridor = try #require(Corridor(encodedPolyline: "_p~iF~ps|U_ulLnnqC_mqNvxq`@"))
        let expected = [GeoPoint(lat: 38.5, lon: -120.2), GeoPoint(lat: 40.7, lon: -120.95),
                        GeoPoint(lat: 43.252, lon: -126.453)]
        #expect(corridor.polyline.count == 3)
        for (a, b) in zip(corridor.polyline, expected) {
            #expect(a.lat.isApproximately(b.lat) && a.lon.isApproximately(b.lon))
        }
        #expect(Corridor.encode(expected) == "_p~iF~ps|U_ulLnnqC_mqNvxq`@")
        #expect(Corridor(encodedPolyline: "!!!") == nil)
    }
}

extension Double {
    func isApproximately(_ other: Double, tolerance: Double = 1e-9) -> Bool { abs(self - other) <= tolerance }
}
