import Foundation

/// A data-source notice (plan §12.5): who provides the data and what it may be used for. The full text is in
/// `GET /v1/meta`; answers that carry data name the notices that apply by id, so a client on a slow link fetches the
/// texts once and caches them by `NoticesBlock.version`.
public struct Notice: Codable, Sendable, Equatable {
    /// Stable id: `supplementary`, or a `source.provider` value (`noaa`, `noaa-tg`, `faa-nms`).
    public var id: String
    /// The `source.provider` values the notice covers; empty for a notice about all data.
    public var providers: [String]
    public var title: String
    public var text: String

    public init(id: String, providers: [String], title: String, text: String) {
        self.id = id
        self.providers = providers
        self.title = title
        self.text = text
    }
}

/// The notices of `GET /v1/meta`. `version` changes whenever a text changes.
public struct NoticesBlock: Codable, Sendable, Equatable {
    public var version: String
    public var items: [Notice]

    public init(version: String, items: [Notice]) {
        self.version = version
        self.items = items
    }
}

/// When a feed last completed a successful check of its source (`feed_state.last_ok_at`, to the minute), for the
/// app's "data age". A check that found nothing new still counts: the data was current then.
public struct FeedStatus: Codable, Sendable, Equatable {
    /// `metar`, `taf`, `sigmet`, `sigmet-gateway`, `advisory`, `notam`.
    public var feed: String
    public var provider: String
    /// Absent until the feed's first success.
    public var updatedAt: Date?

    public init(feed: String, provider: String, updatedAt: Date?) {
        self.feed = feed
        self.provider = provider
        self.updatedAt = updatedAt
    }
}

/// The notice texts and which answers they apply to. Wording rules (plan §12.5): NOTAMs are never called "FAA NOTAMs"
/// or "official"; advisories name the issuing centre; everything is supplementary information.
public enum Notices {
    public static let version = "2026-12-03.2"

    public static let supplementary = Notice(
        id: "supplementary", providers: [],
        title: "Supplementary information",
        text: "blinkHub data is supplementary information only. It is not an approved briefing source and does not "
            + "replace the operator's approved flight briefing.")

    public static let noaa = Notice(
        id: "noaa", providers: ["noaa"],
        title: "METAR, TAF and SIGMET",
        text: "Weather reports, forecasts and SIGMETs come from the public data of the NOAA Aviation Weather Center. "
            + "They are provided without a service level and may be delayed or incomplete. SIGMETs are those NOAA "
            + "receives and decodes; a FIR's own SIGMETs may be missing.")

    public static let noaaTG = Notice(
        id: "noaa-tg", providers: ["noaa-tg"],
        title: "Advisories and gateway SIGMETs",
        text: "Volcanic ash and tropical cyclone advisories are issued by the advisory centre named in each one and are "
            + "relayed by the public NOAA/NWS telecommunication gateway, without a service level. Only the latest "
            + "bulletin per header is relayed. SIGMETs marked with this source come from the same gateway and fill "
            + "gaps in the NOAA Aviation Weather Center feed.")

    public static let faaNMS = Notice(
        id: "faa-nms", providers: ["faa-nms"],
        title: "NOTAMs",
        text: "NOTAMs are obtained through the FAA NOTAM Management Service (NMS). They are not FAA data and not an FAA "
            + "product. NMS is not the authoritative source for non-US NOTAMs and may be incomplete. No warranty of "
            + "accuracy, completeness or timeliness is given.")

    public static let all = [supplementary, noaa, noaaTG, faaNMS]

    public static var block: NoticesBlock { NoticesBlock(version: version, items: all) }

    /// The notice ids of an answer: `supplementary` first, then one per provider, in a fixed order.
    public static func ids(providers: Set<String>) -> [String] {
        [supplementary.id] + [noaa, noaaTG, faaNMS].filter { providers.contains($0.id) }.map(\.id)
    }

    /// The providers behind a subscription's products (`metar`, `taf`, `sigmet`, `notam`, `vaa`, `tca`).
    public static func providers(products: [String]) -> Set<String> {
        var result = Set<String>()
        for product in products {
            switch product {
            case "metar", "taf": result.insert(noaa.id)
            case "sigmet": result.formUnion([noaa.id, noaaTG.id])
            case "notam": result.insert(faaNMS.id)
            case "vaa", "tca": result.insert(noaaTG.id)
            default: break
            }
        }
        return result
    }

    /// The feeds that refresh a product, for the data age of a subscription's answers.
    public static func feeds(product: String) -> [String] {
        switch product {
        case "metar", "taf", "notam": [product]
        case "sigmet": ["sigmet", "sigmet-gateway"]
        case "vaa", "tca": ["advisory"]
        default: []
        }
    }

    public static let weather = ids(providers: [noaa.id])
    public static let sigmets = ids(providers: [noaa.id, noaaTG.id])
    public static let notams = ids(providers: [faaNMS.id])
    public static let advisories = ids(providers: [noaaTG.id])

    /// A feed time as served: the start of its minute, so answers built within one minute stay byte-identical.
    public static func minute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }
}
