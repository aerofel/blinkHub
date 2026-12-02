import Foundation

// Decoded METAR and TAF models. Seeded from starLOG's BriefingKit (`Models/Weather.swift`) so that both sides read
// ceiling and visibility identically; extended for the server (plan §8.2): cloud layers, temperature, dew point, QNH,
// RVR, trend. Decoded values are extras: the raw text stays authoritative.

/// What a weather group says about one field.
///
/// - `unchanged`: the group says nothing about it. In a change group that means "as before"; in an observation or a
///   TAF base group there is no "before", so readers treat it as unknown.
/// - `cleared`: the group says the field is now absent (no ceiling, `NSW`).
/// - `value`: the group gives it.
/// - `unknown`: the group mentions it but it could not be read (`VV///`).
public enum WeatherField<Value: Sendable & Equatable>: Sendable, Equatable {
    case unchanged, cleared, value(Value), unknown
}

/// One cloud layer or vertical visibility as reported.
public struct CloudLayer: Codable, Sendable, Equatable {
    /// `FEW`, `SCT`, `BKN`, `OVC` or `VV`.
    public var cover: String
    /// Base in feet; nil when not readable (`///`).
    public var baseFt: Int?
    /// `CB` or `TCU`.
    public var type: String?

    public init(cover: String, baseFt: Int?, type: String? = nil) {
        self.cover = cover
        self.baseFt = baseFt
        self.type = type
    }
}

/// One runway visual range group (`R16/0600V1000U`).
public struct RunwayVisualRange: Codable, Sendable, Equatable {
    public var runway: String
    /// Metres (feet groups are converted). With `maxMetres` the range varies between the two.
    public var metres: Int
    public var maxMetres: Int?
    /// `P` (more than) or `M` (less than) on the lower value.
    public var bound: String?
    /// `U` up, `D` down, `N` no change.
    public var tendency: String?

    public init(runway: String, metres: Int, maxMetres: Int? = nil, bound: String? = nil, tendency: String? = nil) {
        self.runway = runway
        self.metres = metres
        self.maxMetres = maxMetres
        self.bound = bound
        self.tendency = tendency
    }
}

/// One decoded METAR or TAF group.
///
/// Field presence: wind is given when `windKt != nil`. Visibility is given when `visibilityM != nil` (CAVOK gives
/// 9999). The ceiling is read through `ceiling`. Phenomena: `[]` unchanged, `["NSW"]` cleared, otherwise the tokens.
public struct DecodedWeather: Codable, Sendable, Equatable {
    public var windFromDeg: Int?
    public var windVariable: Bool
    public var windKt: Int?
    public var gustKt: Int?
    public var visibilityM: Int?
    /// Lowest BKN/OVC/VV base that could be read. nil = none, not reported, or unknown: read `ceiling` for which.
    public var ceilingFt: Int?
    public var cavok: Bool
    /// "TSRA", "+SHRA", "FG"; `["NSW"]` clears them.
    public var phenomena: [String]
    /// The group carried a cloud, `VV`, `NSC`, `SKC`, `CLR`, `NCD` or `CAVOK` token.
    public var cloudsReported: Bool
    /// The group carried a cloud or `VV` token whose base could not be read.
    public var ceilingUnknown: Bool
    /// Every cloud layer and vertical visibility, in order (server extension).
    public var layers: [CloudLayer]

    public init(windFromDeg: Int? = nil, windVariable: Bool = false, windKt: Int? = nil, gustKt: Int? = nil,
                visibilityM: Int? = nil, ceilingFt: Int? = nil, cavok: Bool = false, phenomena: [String] = [],
                cloudsReported: Bool = false, ceilingUnknown: Bool = false, layers: [CloudLayer] = []) {
        self.windFromDeg = windFromDeg
        self.windVariable = windVariable
        self.windKt = windKt
        self.gustKt = gustKt
        self.visibilityM = visibilityM
        self.ceilingFt = ceilingFt
        self.cavok = cavok
        self.phenomena = phenomena
        self.cloudsReported = cloudsReported
        self.ceilingUnknown = ceilingUnknown
        self.layers = layers
    }

    /// What this group says about the ceiling.
    public var ceiling: WeatherField<Int> {
        if ceilingUnknown { return .unknown }
        guard cloudsReported else { return .unchanged }
        if let ceilingFt { return .value(ceilingFt) }
        return .cleared
    }
}

/// A decoded METAR or SPECI.
public struct DecodedMetar: Sendable, Equatable {
    public var station: String
    /// The normalised text (white space collapsed, final `=` removed).
    public var raw: String
    public var observedAt: Date
    public var isSpeci: Bool
    public var isCorrected: Bool
    public var isAuto: Bool
    public var weather: DecodedWeather
    public var temperatureC: Int?
    public var dewpointC: Int?
    /// QNH in hectopascals (`Q1013`, or `A2992` converted).
    public var qnhHPa: Int?
    /// The altimeter setting as reported in inches (`A2992` → 29.92).
    public var altimeterInHg: Double?
    public var rvr: [RunwayVisualRange]
    /// `NOSIG`, `BECMG …`, `TEMPO …` as published.
    public var trend: String?
    public var remarks: String?
}

public enum TafGroupKind: Codable, Sendable, Equatable {
    case base, from, becmg, tempo, prob(Int), probTempo(Int)
}

public struct TafGroup: Codable, Sendable, Equatable {
    public var kind: TafGroupKind
    public var from: Date
    public var to: Date
    public var weather: DecodedWeather

    public init(kind: TafGroupKind, from: Date, to: Date, weather: DecodedWeather) {
        self.kind = kind
        self.from = from
        self.to = to
        self.weather = weather
    }
}

/// A decoded TAF. Unlike starLOG's model, a correction is kept apart from an amendment (plan §8.3).
public struct DecodedTaf: Sendable, Equatable {
    public var station: String
    public var raw: String
    public var issuedAt: Date
    public var validFrom: Date
    public var validTo: Date
    public var groups: [TafGroup]
    public var isAmended: Bool
    public var isCorrected: Bool
    public var isCancelled: Bool

    /// The lowest ceiling and visibility forecast by any group overlapping `[from, to)` (all groups, TEMPO and PROB
    /// included: the worst case, for limits and significance). nil when no overlapping group gives a value.
    public func worst(from: Date, to: Date) -> (ceilingFt: Int?, visibilityM: Int?) {
        var ceiling: Int?, visibility: Int?
        for g in groups where g.from < to && g.to > from {
            if case .value(let c) = g.weather.ceiling { ceiling = min(ceiling ?? .max, c) }
            if let v = g.weather.visibilityM { visibility = min(visibility ?? .max, v) }
        }
        return (ceiling, visibility)
    }
}
