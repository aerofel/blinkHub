import Foundation

/// One area of an advisory at one time step: a volcanic ash cloud layer, or the cumulonimbus area of a cyclone.
/// `polygon` is an open ring of `[lat, lon]` pairs when coordinates were given; `text` is the step as published
/// (`NO VA EXP`, `VA NOT IDENTIFIABLE FM SATELLITE DATA …`), so a step without coordinates still says something.
public struct AdvisoryArea: Codable, Sendable, Equatable {
    /// `obs` (observed or estimated) or `+6`, `+12`, … hours.
    public var step: String
    public var validAt: Date?
    public var baseFL: Int?
    public var topFL: Int?
    public var polygon: [[Double]]?
    /// Radius around the cyclone centre (`WI 250NM OF TC CENTRE`).
    public var radiusNM: Int?
    public var movement: String?
    public var text: String

    public init(step: String, validAt: Date? = nil, baseFL: Int? = nil, topFL: Int? = nil, polygon: [[Double]]? = nil,
                radiusNM: Int? = nil, movement: String? = nil, text: String) {
        self.step = step
        self.validAt = validAt
        self.baseFL = baseFL
        self.topFL = topFL
        self.polygon = polygon
        self.radiusNM = radiusNM
        self.movement = movement
        self.text = text
    }
}

/// One forecast position of a tropical cyclone.
public struct AdvisoryTrackPoint: Codable, Sendable, Equatable {
    /// `+6`, `+12`, … hours.
    public var step: String
    public var validAt: Date?
    /// `[lat, lon]`.
    public var position: [Double]?
    public var maxWindKt: Int?
    public var text: String

    public init(step: String, validAt: Date? = nil, position: [Double]? = nil, maxWindKt: Int? = nil, text: String) {
        self.step = step
        self.validAt = validAt
        self.position = position
        self.maxWindKt = maxWindKt
        self.text = text
    }
}

/// A volcanic ash (`vaa`) or tropical cyclone (`tca`) advisory as served (plan §3.4). The raw text is authoritative;
/// every decoded field is an extra and absent when the bulletin does not give it.
public struct Advisory: Codable, Sendable, Equatable {
    /// `<issuer>-<header>-<issue time yyyyMMddTHHmmZ>`, e.g. `ADRM-FVAU04-20261201T0203Z`.
    public var id: String
    /// `vaa` or `tca`.
    public var type: String
    /// The advisory centre as named in the bulletin (`DARWIN`, `NADI`, …).
    public var centre: String
    /// ICAO indicator of the issuing office (`ADRM`).
    public var issuer: String
    /// WMO bulletin header (`FVAU04`).
    public var header: String
    /// Volcano name and number, or cyclone name.
    public var subject: String
    public var advisoryNumber: String?
    public var issuedAt: Date
    /// Volcano position, or the observed cyclone centre: `[lat, lon]`.
    public var position: [Double]?
    /// Geographic area named in a VAA (`INDONESIA`).
    public var region: String?
    public var areas: [AdvisoryArea]
    /// Forecast positions of a cyclone (empty for a VAA).
    public var track: [AdvisoryTrackPoint]
    public var movement: String?
    /// `INTST CHANGE` of a TCA (`INTSF`, `WKN`, `NC`).
    public var intensityChange: String?
    public var pressureHPa: Int?
    public var maxWindKt: Int?
    public var remarks: String?
    public var nextAt: Date?
    /// End of validity: the last forecast time, or issue + 18 h (VAA) / 24 h (TCA) without one.
    public var validTo: Date
    /// `STATUS: TEST` or `STATUS: EXER`: served only on request.
    public var isTest: Bool
    /// The bulletin says no further advisories follow.
    public var isFinal: Bool
    public var raw: String
    public var source: SourceInfo

    public init(id: String, type: String, centre: String, issuer: String, header: String, subject: String,
                advisoryNumber: String?, issuedAt: Date, position: [Double]?, region: String?, areas: [AdvisoryArea],
                track: [AdvisoryTrackPoint], movement: String?, intensityChange: String?, pressureHPa: Int?,
                maxWindKt: Int?, remarks: String?, nextAt: Date?, validTo: Date, isTest: Bool, isFinal: Bool,
                raw: String, source: SourceInfo) {
        self.id = id
        self.type = type
        self.centre = centre
        self.issuer = issuer
        self.header = header
        self.subject = subject
        self.advisoryNumber = advisoryNumber
        self.issuedAt = issuedAt
        self.position = position
        self.region = region
        self.areas = areas
        self.track = track
        self.movement = movement
        self.intensityChange = intensityChange
        self.pressureHPa = pressureHPa
        self.maxWindKt = maxWindKt
        self.remarks = remarks
        self.nextAt = nextAt
        self.validTo = validTo
        self.isTest = isTest
        self.isFinal = isFinal
        self.raw = raw
        self.source = source
    }
}

/// `GET /v1/advisories`. Without a cursor, or when the filters changed since it (`fullReload: true`), `advisories`
/// holds every advisory in effect; otherwise only those new or changed since the cursor, and `removed` the ids of
/// those that ended or left the filter. `complete` is true when the last run of the feed succeeded.
public struct AdvisoriesResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var advisories: [Advisory]
    public var removed: [String]
    public var cursor: String
    public var fullReload: Bool
    public var complete: Bool
    /// Ids of the notices in `GET /v1/meta` that apply (Phase 6).
    public var notices: [String]

    public init(advisories: [Advisory], removed: [String], cursor: String, fullReload: Bool, complete: Bool) {
        self.schemaVersion = 1
        self.advisories = advisories
        self.removed = removed
        self.cursor = cursor
        self.fullReload = fullReload
        self.complete = complete
        self.notices = Notices.advisories
    }
}
