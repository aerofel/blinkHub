import Foundation

/// The route corridor of a subscription: a polyline of `[lat, lon]` pairs (contract §5) or, shorter on the wire, an
/// encoded polyline (precision 5, as on `/sigmets`). Exactly one of the two.
public struct CorridorSpec: Codable, Sendable, Equatable {
    public var polyline: [[Double]]?
    public var encoded: String?
    public var halfWidthNM: Int?

    public init(polyline: [[Double]]? = nil, encoded: String? = nil, halfWidthNM: Int? = nil) {
        self.polyline = polyline
        self.encoded = encoded
        self.halfWidthNM = halfWidthNM
    }
}

/// `PUT /v1/subscriptions/{flightKey}` (contract §5). `firs` and `corridor.encoded` are additions (plan §6.9, §19);
/// `deviceID` is accepted and ignored: the device is the one of the bearer token.
public struct SubscriptionRequest: Codable, Sendable, Equatable {
    public var deviceID: String?
    public var airports: [String]
    public var firs: [String]?
    public var corridor: CorridorSpec?
    public var packageCreatedAt: Date?
    public var limits: WeatherLimits?
    public var validUntil: Date
    public var products: [String]?

    public init(deviceID: String? = nil, airports: [String], firs: [String]? = nil, corridor: CorridorSpec? = nil,
                packageCreatedAt: Date? = nil, limits: WeatherLimits? = nil, validUntil: Date,
                products: [String]? = nil) {
        self.deviceID = deviceID
        self.airports = airports
        self.firs = firs
        self.corridor = corridor
        self.packageCreatedAt = packageCreatedAt
        self.limits = limits
        self.validUntil = validUntil
        self.products = products
    }
}

/// The answer to `PUT /v1/subscriptions/{flightKey}`. `snapshotRequired` is true when the subscription is new (or
/// was expired): the client loads `GET /v1/subscriptions/{id}/snapshot` before reading changes.
public struct SubscriptionResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var subscriptionID: String
    public var lastSeq: UInt64
    public var snapshotRequired: Bool
    public var validUntil: Date

    public init(subscriptionID: String, lastSeq: UInt64, snapshotRequired: Bool, validUntil: Date) {
        self.schemaVersion = 1
        self.subscriptionID = subscriptionID
        self.lastSeq = lastSeq
        self.snapshotRequired = snapshotRequired
        self.validUntil = validUntil
    }
}

/// The item carried inline by an event: the wire object of its kind (contract §3).
public enum EventItem: Sendable, Equatable, Encodable {
    case metar(Metar)
    case taf(Taf)
    case notam(Notam)
    case sigmet(Sigmet)
    case advisory(Advisory)

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .metar(let v): try c.encode(v)
        case .taf(let v): try c.encode(v)
        case .notam(let v): try c.encode(v)
        case .sigmet(let v): try c.encode(v)
        case .advisory(let v): try c.encode(v)
        }
    }
}

/// One event of a subscription (contract §6, plan §19). `icao`, `ref`, `issuedAt` and `item` are absent when null.
///
/// `action`: `new` (hold the item, replacing a held copy of the same identity), `replace` (a NOTAMR: drop `icao` +
/// `ref`, hold the item), `cancel` (`ref` ended early: drop it; the item, when present, is the NOTAMC), `remove`
/// (`ref` left the subscription's scope: drop it). For `subscription.expired` the action is `cancel`.
public struct Event: Codable, Sendable, Equatable {
    public var seq: UInt64
    public var eventID: String
    /// `metar`, `taf`, `notam`, `sigmet`, `advisory` or `subscription.expired`.
    public var kind: String
    public var icao: String?
    public var ref: String?
    public var action: String
    public var issuedAt: Date?
    public var sentAt: Date
    public var significance: Significance
    public var lastMinute: Bool
    public var item: EventItem?
    /// Stream frames only (plan §20): the `seq` of the previous frame on this socket, or the `after` of the
    /// connection for the first. Coalescing skips sequence numbers, so on the stream a gap is `prevSeq > lastSeq`.
    public var prevSeq: UInt64?

    public init(seq: UInt64, eventID: String, kind: String, icao: String?, ref: String?, action: String,
                issuedAt: Date?, sentAt: Date, significance: Significance, lastMinute: Bool, item: EventItem? = nil,
                prevSeq: UInt64? = nil) {
        self.seq = seq
        self.eventID = eventID
        self.kind = kind
        self.icao = icao
        self.ref = ref
        self.action = action
        self.issuedAt = issuedAt
        self.sentAt = sentAt
        self.significance = significance
        self.lastMinute = lastMinute
        self.item = item
        self.prevSeq = prevSeq
    }

    enum CodingKeys: String, CodingKey {
        case seq, eventID, kind, icao, ref, action, issuedAt, sentAt, significance, lastMinute, item, prevSeq
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(UInt64.self, forKey: .seq)
        eventID = try c.decode(String.self, forKey: .eventID)
        kind = try c.decode(String.self, forKey: .kind)
        icao = try c.decodeIfPresent(String.self, forKey: .icao)
        ref = try c.decodeIfPresent(String.self, forKey: .ref)
        action = try c.decode(String.self, forKey: .action)
        issuedAt = try c.decodeIfPresent(Date.self, forKey: .issuedAt)
        sentAt = try c.decode(Date.self, forKey: .sentAt)
        significance = try c.decode(Significance.self, forKey: .significance)
        lastMinute = try c.decodeIfPresent(Bool.self, forKey: .lastMinute) ?? false
        prevSeq = try c.decodeIfPresent(UInt64.self, forKey: .prevSeq)
        guard c.contains(.item), try !c.decodeNil(forKey: .item) else {
            item = nil
            return
        }
        switch kind {
        case "metar": item = .metar(try c.decode(Metar.self, forKey: .item))
        case "taf": item = .taf(try c.decode(Taf.self, forKey: .item))
        case "notam": item = .notam(try c.decode(Notam.self, forKey: .item))
        case "sigmet": item = .sigmet(try c.decode(Sigmet.self, forKey: .item))
        case "advisory": item = .advisory(try c.decode(Advisory.self, forKey: .item))
        default: item = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(seq, forKey: .seq)
        try c.encode(eventID, forKey: .eventID)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(icao, forKey: .icao)
        try c.encodeIfPresent(ref, forKey: .ref)
        try c.encode(action, forKey: .action)
        try c.encodeIfPresent(issuedAt, forKey: .issuedAt)
        try c.encode(sentAt, forKey: .sentAt)
        try c.encode(significance, forKey: .significance)
        try c.encode(lastMinute, forKey: .lastMinute)
        try c.encodeIfPresent(item, forKey: .item)
        try c.encodeIfPresent(prevSeq, forKey: .prevSeq)
    }
}

/// A state check (plan §6.8): the number and digest of the NOTAMs, SIGMETs and advisories the subscription holds at
/// `asOf`. The digest is the first 16 hex characters of the SHA-256 of the sorted keys joined by `\n`.
public struct Inventory: Codable, Sendable, Equatable {
    public var count: Int
    public var digest: String

    public init(count: Int, digest: String) {
        self.count = count
        self.digest = digest
    }

    /// `notam|<location>|<designator>`, e.g. `notam|NWWW|A1437/26`.
    public static func key(notam: Notam) -> String {
        "notam|\(notam.location)|\(NotamDesignator(series: notam.id.series, number: notam.id.number, year: notam.id.year).designator)"
    }

    /// `sigmet|<id>`.
    public static func key(sigmet: Sigmet) -> String { "sigmet|\(sigmet.id)" }

    /// `vaa|<id>` or `tca|<id>`.
    public static func key(advisory: Advisory) -> String { "\(advisory.type)|\(advisory.id)" }

    /// The text the digest is computed over: the keys sorted by their UTF-8 bytes, joined by a line feed.
    public static func canonicalText(_ keys: [String]) -> String {
        keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }.joined(separator: "\n")
    }
}

/// `GET /v1/changes` (contract §4, plan §6.6). `more` is true when the answer stopped at its size limit: call again
/// with `after=lastSeq`. `asOf` and `inventory` are present with `inventory=1`.
public struct ChangesResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var events: [Event]
    public var lastSeq: UInt64
    public var more: Bool
    public var asOf: Date?
    public var inventory: Inventory?
    /// When each feed of the subscription's products last checked its source, to the minute (Phase 6).
    public var feeds: [String: Date]

    public init(events: [Event], lastSeq: UInt64, more: Bool, asOf: Date? = nil, inventory: Inventory? = nil,
                feeds: [String: Date] = [:]) {
        self.schemaVersion = 1
        self.events = events
        self.lastSeq = lastSeq
        self.more = more
        self.asOf = asOf
        self.inventory = inventory
        self.feeds = feeds
    }
}

/// `GET /v1/subscriptions/{id}/snapshot` (plan §6.6, §19): everything the subscription holds, and the `lastSeq` it
/// reflects. Weather as `/weather` (latest METAR, latest and previous TAF), NOTAMs as `/notams` (NOTAMN and NOTAMR in
/// effect or to come), SIGMETs and advisories in the corridor.
public struct SnapshotResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var subscriptionID: String
    public var lastSeq: UInt64
    public var asOf: Date
    public var validUntil: Date
    public var metars: [Metar]
    public var tafs: [Taf]
    public var notams: [Notam]
    public var sigmets: [Sigmet]
    public var advisories: [Advisory]
    public var weatherCoverage: [String: Coverage]
    public var notamCoverage: [String: Coverage]
    public var sigmetsComplete: Bool
    public var advisoriesComplete: Bool
    public var inventory: Inventory
    /// Ids of the notices in `GET /v1/meta` that apply to the subscription's products (Phase 6).
    public var notices: [String]
    /// When each feed of the subscription's products last checked its source, to the minute (Phase 6).
    public var feeds: [String: Date]

    public init(subscriptionID: String, lastSeq: UInt64, asOf: Date, validUntil: Date, metars: [Metar], tafs: [Taf],
                notams: [Notam], sigmets: [Sigmet], advisories: [Advisory], weatherCoverage: [String: Coverage],
                notamCoverage: [String: Coverage], sigmetsComplete: Bool, advisoriesComplete: Bool,
                inventory: Inventory, notices: [String] = Notices.ids(providers: ["noaa", "noaa-tg", "faa-nms"]),
                feeds: [String: Date] = [:]) {
        self.schemaVersion = 1
        self.subscriptionID = subscriptionID
        self.lastSeq = lastSeq
        self.asOf = asOf
        self.validUntil = validUntil
        self.metars = metars
        self.tafs = tafs
        self.notams = notams
        self.sigmets = sigmets
        self.advisories = advisories
        self.weatherCoverage = weatherCoverage
        self.notamCoverage = notamCoverage
        self.sigmetsComplete = sigmetsComplete
        self.advisoriesComplete = advisoriesComplete
        self.inventory = inventory
        self.notices = notices
        self.feeds = feeds
    }
}

/// Coalescing of a `/changes` answer (plan §19): of several events about the same identity only the last is sent;
/// only the last METAR and the last two TAFs per station. An event is dropped when every identity it touches is
/// decided by a later event.
public enum EventCoalescing {
    public struct Entry: Sendable, Equatable {
        public var event: Event
        /// The identity a `replace` holds (the NOTAMR's own designator); for other actions the event's `ref`.
        public var heldRef: String?

        public init(event: Event, heldRef: String? = nil) {
            self.event = event
            self.heldRef = heldRef
        }
    }

    public static func coalesce(_ entries: [Entry]) -> [Event] {
        var decided = Set<String>()
        var perStation: [String: Int] = [:]
        var kept: [Event] = []
        for entry in entries.reversed() {
            let e = entry.event
            switch e.kind {
            case "metar", "taf":
                let key = "\(e.kind)|\(e.icao ?? "")"
                let n = perStation[key, default: 0]
                perStation[key] = n + 1
                if n < (e.kind == "metar" ? 1 : 2) { kept.append(e) }
            case "notam", "sigmet", "advisory":
                func key(_ ref: String?) -> String? { ref.map { "\(e.kind)|\(e.icao ?? "")|\($0)" } }
                let keys: [String]
                switch e.action {
                case "replace": keys = [key(e.ref), key(entry.heldRef)].compactMap { $0 }
                case "new", "update": keys = [key(entry.heldRef ?? e.ref)].compactMap { $0 }
                default: keys = [key(e.ref)].compactMap { $0 }
                }
                if !keys.isEmpty, keys.allSatisfy(decided.contains) { continue }
                decided.formUnion(keys)
                kept.append(e)
            default:
                kept.append(e)
            }
        }
        return kept.reversed()
    }
}
