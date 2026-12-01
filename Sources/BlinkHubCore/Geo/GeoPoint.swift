import Foundation

/// A point on the sphere in decimal degrees.
public struct GeoPoint: Sendable, Equatable, Hashable {
    public var lat: Double
    public var lon: Double

    public init(lat: Double, lon: Double) {
        self.lat = lat
        self.lon = GeoPoint.normalizedLongitude(lon)
    }

    /// The longitude brought into [-180, 180].
    public static func normalizedLongitude(_ lon: Double) -> Double {
        guard lon < -180 || lon > 180 else { return lon }
        var l = (lon + 180).truncatingRemainder(dividingBy: 360)
        if l < 0 { l += 360 }
        return l - 180
    }

    /// Unit vector in Earth-centred coordinates; all spherical arithmetic is done on these, which has no special
    /// case at the antimeridian.
    var vector: Vector3 {
        let φ = lat * .pi / 180, λ = lon * .pi / 180
        return Vector3(x: cos(φ) * cos(λ), y: cos(φ) * sin(λ), z: sin(φ))
    }
}

/// A 3-vector (internal helper for the spherical computations).
struct Vector3: Sendable, Equatable {
    var x, y, z: Double

    static func - (a: Vector3, b: Vector3) -> Vector3 { Vector3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z) }
    static func * (a: Vector3, k: Double) -> Vector3 { Vector3(x: a.x * k, y: a.y * k, z: a.z * k) }

    func dot(_ o: Vector3) -> Double { x * o.x + y * o.y + z * o.z }

    func cross(_ o: Vector3) -> Vector3 {
        Vector3(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }

    var length: Double { dot(self).squareRoot() }

    var normalized: Vector3 {
        let l = length
        return l > 0 ? self * (1 / l) : self
    }
}
