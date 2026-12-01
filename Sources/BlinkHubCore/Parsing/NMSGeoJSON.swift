import Foundation

/// The NOTAM provider's GeoJSON (plan §3.3, task 2 of §16): a full load is a JSON array of features, a delta an
/// envelope `{ status, errors, data: { geojson: [features] } }`, a full-load request answers `data: { url }`. Every
/// NOTAM property is a string; numbers or booleans are accepted and read as text.
public enum NMSGeoJSON {
    public struct Feature: Codable, Sendable, Equatable {
        public var type: String?
        public var geometry: Geometry?
        public var properties: Properties

        public struct Properties: Codable, Sendable, Equatable {
            public var coreNOTAMData: Core
        }

        public struct Core: Codable, Sendable, Equatable {
            public var notam: [String: LenientString]
            public var notamEvent: [String: LenientString]?
            public var notamTranslation: [[String: LenientString]]?
        }

        public var notam: [String: String] { properties.coreNOTAMData.notam.compactMapValues(\.value) }

        /// `notamTranslation[type = ICAO].formattedText`.
        public var icaoText: String? {
            properties.coreNOTAMData.notamTranslation?
                .first { $0["type"]?.value == "ICAO" }?["formattedText"]?.value
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
    }

    /// GeoJSON geometry (RFC 7946, `[lon, lat]`).
    public indirect enum Geometry: Codable, Sendable, Equatable {
        case point([Double])
        case lineString([[Double]])
        case polygon([[[Double]]])
        case multiPolygon([[[[Double]]]])
        case collection([Geometry])
        case other(String)

        enum Keys: String, CodingKey { case type, coordinates, geometries }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let type = try c.decode(String.self, forKey: .type)
            switch type {
            case "Point": self = .point(try c.decode([Double].self, forKey: .coordinates))
            case "LineString": self = .lineString(try c.decode([[Double]].self, forKey: .coordinates))
            case "Polygon": self = .polygon(try c.decode([[[Double]]].self, forKey: .coordinates))
            case "MultiPolygon": self = .multiPolygon(try c.decode([[[[Double]]]].self, forKey: .coordinates))
            case "GeometryCollection": self = .collection(try c.decodeIfPresent([Geometry].self, forKey: .geometries) ?? [])
            default: self = .other(type)
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            switch self {
            case .point(let p): try c.encode("Point", forKey: .type); try c.encode(p, forKey: .coordinates)
            case .lineString(let l): try c.encode("LineString", forKey: .type); try c.encode(l, forKey: .coordinates)
            case .polygon(let p): try c.encode("Polygon", forKey: .type); try c.encode(p, forKey: .coordinates)
            case .multiPolygon(let m): try c.encode("MultiPolygon", forKey: .type); try c.encode(m, forKey: .coordinates)
            case .collection(let g): try c.encode("GeometryCollection", forKey: .type); try c.encode(g, forKey: .geometries)
            case .other(let t): try c.encode(t, forKey: .type)
            }
        }

        /// The outer rings of every polygon, as points.
        public var polygonRings: [[GeoPoint]] {
            switch self {
            case .polygon(let rings): rings.prefix(1).map(Self.points)
            case .multiPolygon(let polys): polys.compactMap(\.first).map(Self.points)
            case .collection(let members): members.flatMap(\.polygonRings)
            default: []
            }
        }

        public var isEmpty: Bool {
            if case .collection(let members) = self { return members.allSatisfy(\.isEmpty) }
            if case .other = self { return true }
            return false
        }

        static func points(_ ring: [[Double]]) -> [GeoPoint] {
            ring.compactMap { $0.count >= 2 ? GeoPoint(lat: $0[1], lon: $0[0]) : nil }
        }
    }

    /// A string, or a number or boolean read as text; null is nil.
    public struct LenientString: Codable, Sendable, Equatable {
        public var value: String?

        public init(_ value: String?) { self.value = value }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { value = nil }
            else if let s = try? c.decode(String.self) { value = s }
            else if let i = try? c.decode(Int.self) { value = String(i) }
            else if let d = try? c.decode(Double.self) { value = String(d) }
            else if let b = try? c.decode(Bool.self) { value = String(b) }
            else { value = nil }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(value)
        }
    }

    /// One element of a feature array; a malformed element is kept as its error, so the rest of the file is read.
    struct Element: Decodable {
        var result: Result<Feature, any Error>

        init(from decoder: any Decoder) throws {
            do { result = .success(try Feature(from: decoder)) } catch { result = .failure(error) }
        }
    }

    public struct Envelope: Decodable {
        public var status: String?
        public var errors: [Message]?
        public var data: Body?

        public struct Message: Decodable, Sendable {
            public var code: LenientString?
            public var message: String?
        }

        public struct Body: Decodable {
            public var url: String?
            var geojson: [Element]?
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notJSON
        case failure(String)

        public var description: String {
            switch self {
            case .notJSON: "the provider answer is not the expected JSON"
            case .failure(let m): "the provider answered Failure: \(m)"
            }
        }
    }

    /// The full-load file: an array of features.
    public static func parseFullLoad(_ data: Data) throws(Failure) -> ParseReport<NMSNotamRecord> {
        guard let elements = try? JSONDecoder().decode([Element].self, from: data) else { throw .notJSON }
        return records(elements)
    }

    /// A delta (or any filtered query) answer.
    public static func parseQuery(_ data: Data) throws(Failure) -> ParseReport<NMSNotamRecord> {
        let envelope = try self.envelope(data)
        return records(envelope.data?.geojson ?? [])
    }

    /// The envelope of an answer; `status: Failure` throws with the provider's messages.
    public static func envelope(_ data: Data) throws(Failure) -> Envelope {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { throw .notJSON }
        if envelope.status?.lowercased() == "failure" {
            let text = (envelope.errors ?? []).compactMap(\.message).joined(separator: "; ")
            throw .failure(String(text.prefix(200)))
        }
        return envelope
    }

    static func records(_ elements: [Element]) -> ParseReport<NMSNotamRecord> {
        var report = ParseReport<NMSNotamRecord>()
        for (i, element) in elements.enumerated() {
            switch element.result {
            case .failure:
                report.rejects.append(.init(index: i + 1, reason: "malformed feature"))
            case .success(let feature):
                switch NMSNotamRecord.make(feature) {
                case .success(let r): report.records.append(r)
                case .failure(let reason): report.rejects.append(.init(index: i + 1, reason: reason.rawValue))
                }
            }
        }
        return report
    }
}

/// One NOTAM of the provider, for one location: the parsed ICAO text first, the provider's structured fields where the
/// text says nothing.
public struct NMSNotamRecord: Sendable, Equatable {
    public var upstreamID: String
    public var id: NotamDesignator
    public var action: ICAONotam.Action
    public var reference: NotamDesignator?
    public var location: String
    public var fir: String?
    public var q: NotamQLine
    public var validFrom: Date
    public var validTo: Date?
    public var isPermanent: Bool
    public var isEstimatedEnd: Bool
    public var schedule: String?
    public var text: String?
    public var lowerLimit: String?
    public var upperLimit: String?
    public var issued: Date
    public var lastUpdated: Date?
    /// Set by the provider on a NOTAM that a NOTAMR or NOTAMC ended (deltas only).
    public var cancelledAt: Date?
    public var accountID: String?
    /// The ICAO text, authoritative.
    public var raw: String
    public var geometry: NMSGeoJSON.Geometry?
    public var feature: NMSGeoJSON.Feature

    public enum Reject: String, Error, Sendable {
        case snowtam = "SNOWTAM (not served)"
        case noText = "no ICAO text"
        case noNumberLine = "no NOTAM number line in the text"
        case noLocation = "no ICAO location"
        case noTimes = "no issue time"
        case noID = "no provider id"
    }

    static func make(_ f: NMSGeoJSON.Feature) -> Result<NMSNotamRecord, Reject> {
        let n = f.notam
        guard let upstreamID = n["id"], !upstreamID.isEmpty, upstreamID.count <= 32 else { return .failure(.noID) }
        if let series = n["series"], series.count == 4, series.hasPrefix("SW") { return .failure(.snowtam) }
        guard let raw = f.icaoText else { return .failure(.noText) }
        guard let parsed = try? ICAONotam.parse(raw) else { return .failure(.noNumberLine) }
        let location = [n["icaoLocation"], parsed.locations.first, n["location"]]
            .compactMap { $0 }.first(where: { isICAO($0) })
        guard let location else { return .failure(.noLocation) }
        guard let issued = n["issued"].flatMap(ISOTime.parse) else { return .failure(.noTimes) }

        var q = parsed.q ?? NotamQLine()
        q.fir = q.fir ?? n["affectedFir"].flatMap { isICAO($0) ? $0 : nil }
        q.code = q.code ?? n["selectionCode"].flatMap { $0.count == 5 ? $0 : nil }
        q.traffic = q.traffic ?? n["traffic"].flatMap(trimmed)
        q.purpose = q.purpose ?? n["purpose"].flatMap(trimmed)
        q.scope = q.scope ?? n["scope"].flatMap(trimmed)
        q.lowerFL = q.lowerFL ?? n["minimumFl"].flatMap { $0.count == 3 ? Int($0) : nil }
        q.upperFL = q.upperFL ?? n["maximumFl"].flatMap { $0.count == 3 ? Int($0) : nil }
        if q.lat == nil, let c = n["coordinates"].flatMap(ICAONotam.parseCoordinates) {
            q.lat = c.lat
            q.lon = c.lon
        }
        if q.radiusNM == nil { q.radiusNM = n["radius"].flatMap { Int($0) } }

        let end = n["effectiveEnd"]
        let validFrom = parsed.validFrom ?? n["effectiveStart"].flatMap(ISOTime.parse) ?? issued
        var validTo = parsed.validTo
        var isPermanent = parsed.isPermanent
        if validTo == nil, !isPermanent {
            if end == "PERM" { isPermanent = parsed.action != .cancel } else { validTo = end.flatMap(ISOTime.parse) }
        }
        let estimated = parsed.isEstimatedEnd || (parsed.validTo == nil && n["estimated"]?.lowercased() == "true")

        return .success(NMSNotamRecord(
            upstreamID: upstreamID, id: parsed.id, action: parsed.action, reference: parsed.reference,
            location: location, fir: q.fir, q: q, validFrom: validFrom, validTo: isPermanent ? nil : validTo,
            isPermanent: isPermanent, isEstimatedEnd: estimated && !isPermanent,
            schedule: parsed.schedule ?? n["schedule"].flatMap(trimmed), text: parsed.text ?? n["text"].flatMap(trimmed),
            lowerLimit: parsed.lowerLimit ?? n["lowerLimit"].flatMap(trimmed),
            upperLimit: parsed.upperLimit ?? n["upperLimit"].flatMap(trimmed),
            issued: issued, lastUpdated: n["lastUpdated"].flatMap(ISOTime.parse),
            cancelledAt: n["cancelationDate"].flatMap(ISOTime.parse), accountID: n["accountId"].flatMap { $0.count <= 8 ? $0 : nil },
            raw: raw, geometry: f.geometry, feature: f))
    }

    /// The footprint for coarse filtering: the provider's polygons, or else the Q-line circle.
    public var boundingBox: BoundingBox? {
        let rings = geometry?.polygonRings ?? []
        if !rings.isEmpty { return BoundingBox(points: rings.flatMap { $0 }) }
        guard let lat = q.lat, let lon = q.lon else { return nil }
        let r = Double(q.radiusNM ?? 0) / 60
        let minLat = max(-90, lat - r), maxLat = min(90, lat + r)
        let cosLat = cos(lat * .pi / 180)
        let dLon = cosLat > 0.01 ? r / cosLat : 180
        if dLon >= 180 || maxLat >= 90 || minLat <= -90 {
            return BoundingBox(minLat: minLat, maxLat: maxLat, minLon: -180, maxLon: 180)
        }
        return BoundingBox(minLat: minLat, maxLat: maxLat, minLon: GeoPoint.normalizedLongitude(lon - dLon),
                           maxLon: GeoPoint.normalizedLongitude(lon + dLon))
    }
}

private func trimmed(_ s: String) -> String? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}
