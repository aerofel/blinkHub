import Foundation

/// One station of the AWC cache file `stations.cache.json` that has an ICAO indicator.
public struct AWCStation: Sendable, Equatable {
    public var icao: String
    public var iata: String?
    public var name: String?
    public var country: String?
    public var lat: Double?
    public var lon: Double?
    public var elevationM: Int?
    public var hasMetar: Bool
    public var hasTaf: Bool
}

public enum AWCStationsJSON {
    struct Item: Decodable, Sendable {
        var icaoId: String?
        var iataId: String?
        var site: String?
        var country: String?
        var lat: Double?
        var lon: Double?
        var elev: Double?
        var siteType: [String]?
    }

    /// Entries without an ICAO indicator (buoys, US-only identifiers) are skipped silently: they are not errors.
    public static func parse(_ data: Data) throws -> ParseReport<AWCStation> {
        let items: [Lenient<Item>]
        do {
            items = try JSONDecoder().decode([Lenient<Item>].self, from: data)
        } catch {
            throw ParseError.malformedDocument("not a JSON array of stations")
        }
        var report = ParseReport<AWCStation>()
        for (n, item) in items.enumerated() {
            switch item.result {
            case .failure(let reason):
                report.rejects.append(.init(index: n + 1, reason: reason.text))
            case .success(let i):
                guard let icao = i.icaoId, isICAO(icao) else { continue }
                let types = i.siteType ?? []
                report.records.append(AWCStation(
                    icao: icao,
                    iata: i.iataId.flatMap { $0.count == 3 ? $0 : nil },
                    name: i.site.map { String($0.prefix(120)) },
                    country: i.country.flatMap { $0.count == 2 ? $0 : nil },
                    lat: i.lat,
                    lon: i.lon,
                    elevationM: i.elev.map { Int($0.rounded()) },
                    hasMetar: types.contains("METAR"),
                    hasTaf: types.contains("TAF")))
            }
        }
        return report
    }
}
