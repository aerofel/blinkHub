import Foundation

/// A polygon on the sphere: an open ring (no repeated closing point), edges along great circles.
public struct GeoPolygon: Sendable, Equatable {
    public var ring: [GeoPoint]

    /// Drops repeated consecutive points and the closing point(s) equal to the first one.
    public init(ring: [GeoPoint]) {
        var r: [GeoPoint] = []
        for p in ring where r.last != p { r.append(p) }
        while r.count > 1, r.first == r.last { r.removeLast() }
        self.ring = r
    }

    public var boundingBox: BoundingBox? { BoundingBox(points: ring) }

    /// Point in polygon on the sphere by winding number: the signed angles subtended at `p` by each edge add up to
    /// ±2π when `p` is inside and to 0 when it is outside. No planar projection, so the antimeridian and the poles
    /// need no special handling (for polygons smaller than a hemisphere).
    public func contains(_ p: GeoPoint) -> Bool {
        guard ring.count >= 3 else { return false }
        let pv = p.vector
        var total = 0.0
        for i in ring.indices {
            let a = ring[i].vector, b = ring[(i + 1) % ring.count].vector
            // Directions from p towards a and b, in the plane tangent at p.
            let ta = a - pv * pv.dot(a), tb = b - pv * pv.dot(b)
            guard ta.length > 1e-15, tb.length > 1e-15 else { return true }  // p is a vertex
            total += atan2(pv.dot(ta.cross(tb)), ta.dot(tb))
        }
        return abs(total) > .pi
    }

    /// The edges as pairs of consecutive vertices, the last one closing the ring.
    var edges: [(GeoPoint, GeoPoint)] {
        ring.indices.map { (ring[$0], ring[($0 + 1) % ring.count]) }
    }
}
