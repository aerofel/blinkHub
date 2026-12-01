/// A latitude/longitude box. When it crosses the antimeridian `wraps` is true and `minLon > maxLon`.
public struct BoundingBox: Sendable, Equatable {
    public var minLat: Double
    public var maxLat: Double
    public var minLon: Double
    public var maxLon: Double

    public var wraps: Bool { minLon > maxLon }

    public init(minLat: Double, maxLat: Double, minLon: Double, maxLon: Double) {
        self.minLat = minLat
        self.maxLat = maxLat
        self.minLon = minLon
        self.maxLon = maxLon
    }

    /// The smallest box holding the points: the longitude range is the complement of the largest empty gap between
    /// consecutive longitudes, so a shape around 180° gets a wrapping box instead of one spanning the globe.
    public init?(points: [GeoPoint]) {
        guard !points.isEmpty else { return nil }
        let lats = points.map(\.lat)
        minLat = lats.min()!
        maxLat = lats.max()!
        let lons = Array(Set(points.map(\.lon))).sorted()
        // The gap after each longitude (the last one wraps round to the first).
        var largestGap = -1.0, gapAfter = lons.count - 1
        for i in lons.indices {
            let next = i + 1 < lons.count ? lons[i + 1] : lons[0] + 360
            if next - lons[i] > largestGap {
                largestGap = next - lons[i]
                gapAfter = i
            }
        }
        if gapAfter == lons.count - 1 {
            minLon = lons.first!
            maxLon = lons.last!
        } else {
            minLon = lons[gapAfter + 1]
            maxLon = lons[gapAfter]
        }
    }

    public func contains(_ p: GeoPoint) -> Bool {
        guard p.lat >= minLat, p.lat <= maxLat else { return false }
        return wraps ? (p.lon >= minLon || p.lon <= maxLon) : (p.lon >= minLon && p.lon <= maxLon)
    }
}
