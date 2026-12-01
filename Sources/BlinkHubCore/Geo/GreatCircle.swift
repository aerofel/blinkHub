import Foundation

/// Distances on a spherical Earth.
public enum GreatCircle {
    /// Mean Earth radius (IUGG), in nautical miles: 6371.0088 km / 1.852.
    public static let earthRadiusNM = 6371.0088 / 1.852

    /// Central angle between two points, in radians (numerically stable for small and large angles).
    public static func centralAngle(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        angle(a.vector, b.vector)
    }

    /// Great-circle distance in nautical miles.
    public static func distanceNM(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        centralAngle(a, b) * earthRadiusNM
    }

    /// Signed cross-track distance in nautical miles from `p` to the great circle through `a` and `b`.
    public static func crossTrackNM(_ p: GeoPoint, from a: GeoPoint, to b: GeoPoint) -> Double {
        let n = a.vector.cross(b.vector).normalized
        return asin(max(-1, min(1, n.dot(p.vector)))) * earthRadiusNM
    }

    /// Shortest distance in nautical miles from `p` to the arc from `a` to `b` (the cross-track distance when the
    /// foot of the perpendicular falls on the arc, otherwise the distance to the nearer end).
    public static func distanceToArcNM(_ p: GeoPoint, from a: GeoPoint, to b: GeoPoint) -> Double {
        angleToArc(p.vector, a.vector, b.vector) * earthRadiusNM
    }

    /// Whether the arcs `a1`–`a2` and `b1`–`b2` cross.
    public static func arcsIntersect(_ a1: GeoPoint, _ a2: GeoPoint, _ b1: GeoPoint, _ b2: GeoPoint) -> Bool {
        arcsIntersect(a1.vector, a2.vector, b1.vector, b2.vector)
    }

    // MARK: - Vector forms

    static func angle(_ u: Vector3, _ v: Vector3) -> Double {
        atan2(u.cross(v).length, u.dot(v))
    }

    static func angleToArc(_ p: Vector3, _ a: Vector3, _ b: Vector3) -> Double {
        let n = a.cross(b)
        guard n.length > 1e-12 else { return angle(p, a) }  // degenerate arc
        let nn = n.normalized
        // Foot of the perpendicular from p onto the great circle (a, b).
        let foot = (p - nn * nn.dot(p)).normalized
        // On the arc when the foot lies between a and b.
        if foot.length > 0, a.cross(foot).dot(n) >= 0, foot.cross(b).dot(n) >= 0 {
            return abs(asin(max(-1, min(1, nn.dot(p)))))
        }
        return min(angle(p, a), angle(p, b))
    }

    static func arcsIntersect(_ a1: Vector3, _ a2: Vector3, _ b1: Vector3, _ b2: Vector3) -> Bool {
        let na = a1.cross(a2), nb = b1.cross(b2)
        let line = na.cross(nb)
        guard line.length > 1e-12 else { return false }  // same or degenerate great circles
        let i = line.normalized
        for candidate in [i, i * -1] {
            if onArc(candidate, a1, a2, na) && onArc(candidate, b1, b2, nb) { return true }
        }
        return false
    }

    private static func onArc(_ p: Vector3, _ a: Vector3, _ b: Vector3, _ n: Vector3) -> Bool {
        a.cross(p).dot(n) >= -1e-12 && p.cross(b).dot(n) >= -1e-12
    }
}
