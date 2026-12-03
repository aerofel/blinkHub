import Foundation

/// The NOTAM number of the contract: `{ series, number, year }`. `series` has one or two letters.
public struct NotamID: Codable, Sendable, Equatable, Hashable {
    public var series: String
    public var number: Int
    public var year: Int

    public init(series: String, number: Int, year: Int) {
        self.series = series
        self.number = number
        self.year = year
    }
}

/// The decoded Q-line, an optional extra of the wire object.
public struct NotamQ: Codable, Sendable, Equatable {
    public var traffic: String?
    public var purpose: String?
    public var scope: String?
    public var lowerFL: Int?
    public var upperFL: Int?
    public var lat: Double?
    public var lon: Double?
    public var radiusNM: Int?

    public init(traffic: String? = nil, purpose: String? = nil, scope: String? = nil, lowerFL: Int? = nil,
                upperFL: Int? = nil, lat: Double? = nil, lon: Double? = nil, radiusNM: Int? = nil) {
        self.traffic = traffic
        self.purpose = purpose
        self.scope = scope
        self.lowerFL = lowerFL
        self.upperFL = upperFL
        self.lat = lat
        self.lon = lon
        self.radiusNM = radiusNM
    }
}

/// A NOTAM as served (contract §3). `designator`, `fir`, `q`, `lowerLimit` and `upperLimit` are additions within v1.
public struct Notam: Codable, Sendable, Equatable {
    public var id: NotamID
    public var location: String
    /// `new`, `replace` or `cancel`.
    public var action: String
    public var references: NotamID?
    public var qCode: String?
    public var validFrom: Date
    public var validTo: Date?
    public var isPermanent: Bool
    public var isEstimatedEnd: Bool
    public var schedule: String?
    public var publishedAt: Date
    public var raw: String
    public var source: SourceInfo
    /// The number as published, e.g. `A1437/22` or `VA0967/26`.
    public var designator: String?
    public var fir: String?
    public var q: NotamQ?
    public var lowerLimit: String?
    public var upperLimit: String?

    public init(id: NotamID, location: String, action: String, references: NotamID?, qCode: String?, validFrom: Date,
                validTo: Date?, isPermanent: Bool, isEstimatedEnd: Bool, schedule: String?, publishedAt: Date,
                raw: String, source: SourceInfo, designator: String? = nil, fir: String? = nil, q: NotamQ? = nil,
                lowerLimit: String? = nil, upperLimit: String? = nil) {
        self.id = id
        self.location = location
        self.action = action
        self.references = references
        self.qCode = qCode
        self.validFrom = validFrom
        self.validTo = validTo
        self.isPermanent = isPermanent
        self.isEstimatedEnd = isEstimatedEnd
        self.schedule = schedule
        self.publishedAt = publishedAt
        self.raw = raw
        self.source = source
        self.designator = designator
        self.fir = fir
        self.q = q
        self.lowerLimit = lowerLimit
        self.upperLimit = upperLimit
    }

    // `validTo`, `schedule` and `references` are always present (null when absent), as in the contract's example;
    // the optional extras are left out when empty.
    enum CodingKeys: String, CodingKey {
        case id, location, action, references, qCode, validFrom, validTo, isPermanent, isEstimatedEnd, schedule,
             publishedAt, raw, source, designator, fir, q, lowerLimit, upperLimit
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(location, forKey: .location)
        try c.encode(action, forKey: .action)
        try c.encode(references, forKey: .references)
        try c.encode(qCode, forKey: .qCode)
        try c.encode(validFrom, forKey: .validFrom)
        try c.encode(validTo, forKey: .validTo)
        try c.encode(isPermanent, forKey: .isPermanent)
        try c.encode(isEstimatedEnd, forKey: .isEstimatedEnd)
        try c.encode(schedule, forKey: .schedule)
        try c.encode(publishedAt, forKey: .publishedAt)
        try c.encode(raw, forKey: .raw)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(designator, forKey: .designator)
        try c.encodeIfPresent(fir, forKey: .fir)
        try c.encodeIfPresent(q, forKey: .q)
        try c.encodeIfPresent(lowerLimit, forKey: .lowerLimit)
        try c.encodeIfPresent(upperLimit, forKey: .upperLimit)
    }
}

/// A NOTAM that is no longer in effect (cancelled, replaced, expired or withdrawn), in a delta answer.
public struct NotamRemoval: Codable, Sendable, Equatable {
    public var id: NotamID
    public var location: String

    public init(id: NotamID, location: String) {
        self.id = id
        self.location = location
    }
}

/// `GET /v1/notams` (contract §4). `removed` is an addition: in a delta, the NOTAMs to drop.
public struct NotamsResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var notams: [Notam]
    public var removed: [NotamRemoval]
    public var cursor: String
    public var fullReload: Bool
    public var coverage: [String: Coverage]
    /// Ids of the notices in `GET /v1/meta` that apply (Phase 6).
    public var notices: [String]

    public init(notams: [Notam], removed: [NotamRemoval], cursor: String, fullReload: Bool,
                coverage: [String: Coverage]) {
        self.schemaVersion = 1
        self.notams = notams
        self.removed = removed
        self.cursor = cursor
        self.fullReload = fullReload
        self.coverage = coverage
        self.notices = Notices.notams
    }
}
