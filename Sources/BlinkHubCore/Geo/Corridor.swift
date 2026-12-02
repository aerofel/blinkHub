import Foundation

/// A route corridor: a polyline and a half-width.
public struct Corridor: Sendable, Equatable {
    public var polyline: [GeoPoint]

    public init(polyline: [GeoPoint]) {
        self.polyline = polyline
    }

    /// Decodes an encoded polyline (Google's algorithm, precision 5). Nil when the text is malformed.
    public init?(encodedPolyline text: String) {
        guard let points = Corridor.decode(text), !points.isEmpty else { return nil }
        polyline = points
    }

    /// Whether any part of the polygon lies within `nm` nautical miles of the route: a vertex near the route, the
    /// route crossing or touching an edge, or the route inside the polygon.
    public func intersects(polygon: GeoPolygon, within nm: Double) -> Bool {
        guard !polyline.isEmpty, !polygon.ring.isEmpty else { return false }
        let limit = nm / GreatCircle.earthRadiusNM
        let segments: [(Vector3, Vector3)] = polyline.count == 1
            ? [(polyline[0].vector, polyline[0].vector)]
            : (0 ..< polyline.count - 1).map { (polyline[$0].vector, polyline[$0 + 1].vector) }
        // Polygon vertices near the route.
        for v in polygon.ring.map(\.vector) {
            for (a, b) in segments where GreatCircle.angleToArc(v, a, b) <= limit { return true }
        }
        // Route points near an edge or inside the polygon.
        for p in polyline {
            if polygon.contains(p) { return true }
            for (a, b) in polygon.edges where GreatCircle.angleToArc(p.vector, a.vector, b.vector) <= limit {
                return true
            }
        }
        // A route segment crossing an edge between vertices.
        for (a, b) in segments {
            for (c, d) in polygon.edges where GreatCircle.arcsIntersect(a, b, c.vector, d.vector) { return true }
        }
        return false
    }

    /// Whether the point lies within `nm` nautical miles of the route.
    public func isNear(_ point: GeoPoint, within nm: Double) -> Bool {
        guard let first = polyline.first else { return false }
        let limit = nm / GreatCircle.earthRadiusNM
        let v = point.vector
        if polyline.count == 1 { return GreatCircle.angleToArc(v, first.vector, first.vector) <= limit }
        return (0 ..< polyline.count - 1).contains {
            GreatCircle.angleToArc(v, polyline[$0].vector, polyline[$0 + 1].vector) <= limit
        }
    }

    /// Encodes points as an encoded polyline (precision 5).
    public static func encode(_ points: [GeoPoint]) -> String {
        var out = ""
        var lastLat = 0, lastLon = 0
        for p in points {
            let lat = Int((p.lat * 1e5).rounded()), lon = Int((p.lon * 1e5).rounded())
            for delta in [lat - lastLat, lon - lastLon] {
                var v = delta < 0 ? ~(delta << 1) : delta << 1
                while v >= 0x20 {
                    out.unicodeScalars.append(Unicode.Scalar(UInt8((0x20 | (v & 0x1f)) + 63)))
                    v >>= 5
                }
                out.unicodeScalars.append(Unicode.Scalar(UInt8(v + 63)))
            }
            lastLat = lat
            lastLon = lon
        }
        return out
    }

    static func decode(_ text: String) -> [GeoPoint]? {
        let bytes = Array(text.utf8)
        var index = 0, lat = 0, lon = 0
        var points: [GeoPoint] = []
        func next() -> Int? {
            var result = 0, shift = 0
            while true {
                guard index < bytes.count, shift < 35 else { return nil }
                let b = Int(bytes[index]) - 63
                index += 1
                guard b >= 0, b < 64 else { return nil }
                result |= (b & 0x1f) << shift
                shift += 5
                if b < 0x20 { break }
            }
            return (result & 1) != 0 ? ~(result >> 1) : result >> 1
        }
        while index < bytes.count {
            guard let dLat = next(), let dLon = next() else { return nil }
            lat += dLat
            lon += dLon
            let p = GeoPoint(lat: Double(lat) / 1e5, lon: Double(lon) / 1e5)
            guard abs(p.lat) <= 90 else { return nil }
            points.append(p)
        }
        return points
    }
}
