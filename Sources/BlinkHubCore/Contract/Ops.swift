import Foundation

// Operator API (`/ops/v1`): read-only views and named watches for trusted local tools, on loopback only, with a
// service token. Described in `docs/ops-openapi.yaml`; not part of the app contract.

/// One feed in `GET /ops/v1/status`.
public struct OpsFeedStatus: Codable, Sendable, Equatable {
    public var name: String
    /// The contract's provider name of the feed's source (`noaa`, `noaa-tg`, `faa-nms`).
    public var source: String
    public var intervalSeconds: Int
    public var lastSuccessAt: Date?
    public var consecutiveFailures: Int
    /// NOTAM feed only: when the last full load was pulled.
    public var lastFullLoadAt: Date?

    public init(name: String, source: String, intervalSeconds: Int, lastSuccessAt: Date?, consecutiveFailures: Int,
                lastFullLoadAt: Date? = nil) {
        self.name = name
        self.source = source
        self.intervalSeconds = intervalSeconds
        self.lastSuccessAt = lastSuccessAt
        self.consecutiveFailures = consecutiveFailures
        self.lastFullLoadAt = lastFullLoadAt
    }
}

/// `GET /ops/v1/status`: feed health, counts, the current change number. No device, app, chat or account data.
public struct OpsStatusResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var version: String
    public var publicBaseURL: String
    public var now: Date
    public var feeds: [OpsFeedStatus]
    /// Products with status `active`, per kind (`metar`, `taf`, `notam`, `sigmet`, `advisory`).
    public var counts: [String: Int]
    /// The current product change number.
    public var changeSeq: UInt64
    /// Change numbers below which a NOTAM or advisory cursor has expired (`410`).
    public var horizons: [String: UInt64]
    public var features: [String]

    public init(version: String, publicBaseURL: String, now: Date, feeds: [OpsFeedStatus], counts: [String: Int],
                changeSeq: UInt64, horizons: [String: UInt64], features: [String]) {
        self.schemaVersion = 1
        self.version = version
        self.publicBaseURL = publicBaseURL
        self.now = now
        self.feeds = feeds
        self.counts = counts
        self.changeSeq = changeSeq
        self.horizons = horizons
        self.features = features
    }
}

/// `GET /ops/v1/notams/search`: NOTAMs in force (or in force at `validAt`) matching the filters, newest stored first.
public struct OpsNotamSearchResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var notams: [Notam]
    /// More rows match: ask again with `cursor=nextCursor`.
    public var more: Bool
    public var nextCursor: String?
    /// `summary`: each `raw` is cut at `OpsNotamSearchResponse.summaryChars` characters, ending with `…`.
    public var fields: String
    public var coverage: Coverage

    public static let summaryChars = 600

    public init(notams: [Notam], more: Bool, nextCursor: String?, fields: String, coverage: Coverage) {
        self.schemaVersion = 1
        self.notams = notams
        self.more = more
        self.nextCursor = nextCursor
        self.fields = fields
        self.coverage = coverage
    }
}

/// `PUT /ops/v1/watches/{name}`: the whole watch. At least one of `airports`, `firs`, `corridor`; no `validUntil`
/// means no expiry.
public struct OpsWatchRequest: Codable, Sendable, Equatable {
    public var airports: [String]?
    public var firs: [String]?
    public var corridor: CorridorSpec?
    public var limits: WeatherLimits?
    public var validUntil: Date?
    public var products: [String]?

    public init(airports: [String]? = nil, firs: [String]? = nil, corridor: CorridorSpec? = nil,
                limits: WeatherLimits? = nil, validUntil: Date? = nil, products: [String]? = nil) {
        self.airports = airports
        self.firs = firs
        self.corridor = corridor
        self.limits = limits
        self.validUntil = validUntil
        self.products = products
    }
}

/// A named watch of one operator: a subscription owned by the operator, matched like any other.
public struct OpsWatch: Codable, Sendable, Equatable {
    public var name: String
    public var airports: [String]
    public var firs: [String]
    /// The corridor as an encoded polyline and its half-width.
    public var corridor: CorridorSpec?
    public var limits: WeatherLimits?
    public var products: [String]
    /// Nil: no expiry.
    public var validUntil: Date?
    /// The watch's last event number.
    public var lastSeq: UInt64
    public var createdAt: Date
    public var updatedAt: Date

    public init(name: String, airports: [String], firs: [String], corridor: CorridorSpec?, limits: WeatherLimits?,
                products: [String], validUntil: Date?, lastSeq: UInt64, createdAt: Date, updatedAt: Date) {
        self.name = name
        self.airports = airports
        self.firs = firs
        self.corridor = corridor
        self.limits = limits
        self.products = products
        self.validUntil = validUntil
        self.lastSeq = lastSeq
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// `GET /ops/v1/watches/{name}` and `PUT …` (`created` on `PUT` only).
public struct OpsWatchResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var watch: OpsWatch
    public var created: Bool?

    public init(watch: OpsWatch, created: Bool? = nil) {
        self.schemaVersion = 1
        self.watch = watch
        self.created = created
    }
}

/// `GET /ops/v1/watches`.
public struct OpsWatchesResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var watches: [OpsWatch]

    public init(watches: [OpsWatch]) {
        self.schemaVersion = 1
        self.watches = watches
    }
}
