import Foundation

/// What a flight subscription watches (contract §5, plan §19): aerodromes, FIRs, a route corridor and the products
/// wanted. Decides, for one item, whether it belongs to the subscription.
///
/// - METAR and TAF: the station is one of `airports`.
/// - NOTAM: item A is one of `airports` (never filtered further); or it is selected through a FIR (item A is the FIR,
///   or the Q-line FIR is it with an en-route or warning scope) and, when there is a corridor, its footprint comes
///   within the half-width of the route. A NOTAM without a footprint is kept: it cannot be placed.
/// - SIGMET: its area lies within the half-width of the corridor; or its FIR is in `firs` and it has no drawable area,
///   or there is no corridor.
/// - Advisory: not a test message, and with a corridor an area, its position, its track or its cumulonimbus radius
///   comes within the half-width; without a corridor every advisory.
public struct SubscriptionScope: Sendable, Equatable {
    public static let allProducts = ["metar", "taf", "notam", "sigmet", "vaa", "tca"]

    public var airports: [String]
    public var firs: [String]
    public var corridor: Corridor?
    public var halfWidthNM: Int
    public var products: [String]

    private let airportSet: Set<String>
    private let firSet: Set<String>
    private let productSet: Set<String>

    public init(airports: [String], firs: [String], corridor: Corridor?, halfWidthNM: Int,
                products: [String] = SubscriptionScope.allProducts) {
        self.airports = airports
        self.firs = firs
        self.corridor = corridor
        self.halfWidthNM = halfWidthNM
        self.products = products
        airportSet = Set(airports)
        firSet = Set(firs)
        productSet = Set(products)
    }

    public static func == (a: SubscriptionScope, b: SubscriptionScope) -> Bool {
        a.airports == b.airports && a.firs == b.firs && a.corridor == b.corridor && a.halfWidthNM == b.halfWidthNM
            && a.products == b.products
    }

    public func wants(_ kind: String) -> Bool { productSet.contains(kind) }

    /// The indicators NOTAMs are looked up by (item A or Q-line FIR): airports and FIRs.
    public var notamLocations: [String] { airports + firs.filter { !airportSet.contains($0) } }

    /// METAR or TAF of a station.
    public func matches(station: String, kind: String) -> Bool {
        wants(kind) && airportSet.contains(station)
    }

    /// A NOTAM; `polygons` is the provider's footprint when it has one.
    public func matches(notam n: Notam, polygons: [GeoPolygon] = []) -> Bool {
        guard wants("notam") else { return false }
        if airportSet.contains(n.location) { return true }
        let throughFIR = firSet.contains(n.location)
            || ((n.fir.map(firSet.contains) ?? false) && Self.isEnRouteScope(n.q?.scope))
        guard throughFIR else { return false }
        guard let corridor else { return true }
        return Self.notamNear(n, polygons: polygons, corridor: corridor, halfWidthNM: Double(halfWidthNM)) ?? true
    }

    /// Q-line scope `E` (en route) or `W` (navigation warning), alone or combined.
    public static func isEnRouteScope(_ scope: String?) -> Bool {
        guard let scope else { return false }
        return scope.contains("E") || scope.contains("W")
    }

    /// Whether a NOTAM's footprint comes within `halfWidthNM` of the route: the provider's polygons when given,
    /// otherwise the Q-line circle. Nil when the NOTAM has no footprint.
    public static func notamNear(_ n: Notam, polygons: [GeoPolygon], corridor: Corridor, halfWidthNM: Double) -> Bool? {
        let usable = polygons.filter { $0.ring.count >= 3 }
        if !usable.isEmpty {
            return usable.contains { corridor.intersects(polygon: $0, within: halfWidthNM) }
        }
        guard let lat = n.q?.lat, let lon = n.q?.lon else { return nil }
        let radius = Double(n.q?.radiusNM ?? 0)
        return corridor.isNear(GeoPoint(lat: lat, lon: lon), within: halfWidthNM + radius)
    }

    public func matches(sigmet s: Sigmet) -> Bool {
        guard wants("sigmet") else { return false }
        switch s.area {
        case .polygon(let ring):
            if let corridor {
                let polygon = GeoPolygon(ring: ring.compactMap(Self.point))
                return corridor.intersects(polygon: polygon, within: Double(halfWidthNM))
            }
            return firSet.contains(s.fir)
        case .undrawn:
            return firSet.contains(s.fir)
        }
    }

    public func matches(advisory a: Advisory) -> Bool {
        guard wants(a.type), !a.isTest else { return false }
        guard let corridor else { return true }
        return Self.advisoryNear(a, corridor: corridor, halfWidthNM: Double(halfWidthNM))
    }

    /// An area polygon, the position, a track position or the cumulonimbus radius around the position within
    /// `halfWidthNM` of the route (the `/advisories` corridor rule).
    public static func advisoryNear(_ a: Advisory, corridor: Corridor, halfWidthNM width: Double) -> Bool {
        for area in a.areas {
            if let ring = area.polygon,
               corridor.intersects(polygon: GeoPolygon(ring: ring.compactMap(point)), within: width) { return true }
            if let radius = area.radiusNM, let p = a.position.flatMap(point),
               corridor.isNear(p, within: width + Double(radius)) { return true }
        }
        let points = (a.position.map { [$0] } ?? []) + a.track.compactMap(\.position)
        return points.compactMap(point).contains { corridor.isNear($0, within: width) }
    }

    /// `[lat, lon]` → point.
    static func point(_ pair: [Double]) -> GeoPoint? {
        pair.count >= 2 ? GeoPoint(lat: pair[0], lon: pair[1]) : nil
    }
}
