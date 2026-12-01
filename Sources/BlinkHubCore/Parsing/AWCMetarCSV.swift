import Foundation

/// One METAR of the AWC cache file `metars.cache.csv`.
public struct AWCMetar: Sendable, Equatable {
    public var station: String
    public var raw: String
    public var observedAt: Date
    public var reportType: String       // METAR | SPECI
    public var isCorrected: Bool
    public var isAuto: Bool
    public var lat: Double?
    public var lon: Double?
    public var tempC: Double?
    public var dewpointC: Double?
    public var windDirDeg: Int?         // nil when variable
    public var windKt: Int?
    public var gustKt: Int?
    public var visibilityM: Int?
    public var qnhHPa: Double?
    public var ceilingFt: Int?
}

/// Parser of `metars.cache.csv` (a header row, then one row per station; `sky_cover` / `cloud_base_ft_agl` repeat).
public enum AWCMetarCSV {
    public static func parse(_ data: Data) throws -> ParseReport<AWCMetar> {
        guard let text = String(data: data, encoding: .utf8) else { throw ParseError.notUTF8 }
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> ParseReport<AWCMetar> {
        var rows = CSVReader.rows(text)[...]
        // Older forms of the file put a few status lines before the header.
        while let first = rows.first, first.first != "raw_text" { rows.removeFirst() }
        guard let header = rows.popFirst() else { throw ParseError.missingHeader("raw_text") }
        func column(_ name: String) -> Int? { header.firstIndex(of: name) }
        guard let iRaw = column("raw_text"), let iStation = column("station_id"),
              let iTime = column("observation_time")
        else { throw ParseError.missingHeader("raw_text, station_id, observation_time") }
        let cover = header.indices.filter { header[$0] == "sky_cover" }
        let base = header.indices.filter { header[$0] == "cloud_base_ft_agl" }
        let iLat = column("latitude"), iLon = column("longitude"), iTemp = column("temp_c"),
            iDew = column("dewpoint_c"), iDir = column("wind_dir_degrees"), iSpeed = column("wind_speed_kt"),
            iGust = column("wind_gust_kt"), iVis = column("visibility_statute_mi"), iAltim = column("altim_in_hg"),
            iCorrected = column("corrected"), iAuto = column("auto"), iType = column("metar_type"),
            iVertVis = column("vert_vis_ft")

        var report = ParseReport<AWCMetar>()
        for (n, row) in rows.enumerated() {
            let index = n + 1
            if row.count == 1, row[0].isEmpty { continue }  // blank line
            guard row.count >= header.count - 1 else {
                report.rejects.append(.init(index: index, reason: "\(row.count) fields, header has \(header.count)"))
                continue
            }
            func value(_ i: Int?) -> String? {
                guard let i, i < row.count else { return nil }
                let v = row[i].trimmingCharacters(in: .whitespaces)
                return v.isEmpty ? nil : v
            }
            guard let raw = value(iRaw) else { report.rejects.append(.init(index: index, reason: "no raw_text")); continue }
            guard let station = value(iStation), isICAO(station) else {
                report.rejects.append(.init(index: index, reason: "bad station_id"))
                continue
            }
            guard let observed = value(iTime).flatMap(ISOTime.parse) else {
                report.rejects.append(.init(index: index, reason: "bad observation_time"))
                continue
            }
            let flags = ReportFlags.metar(raw)
            var ceiling: Int? = nil
            for (c, b) in zip(cover, base) {
                guard let kind = value(c), ["BKN", "OVC", "OVX"].contains(kind), let ft = value(b).flatMap({ Int($0) })
                else { continue }
                ceiling = min(ceiling ?? ft, ft)
            }
            if let vv = value(iVertVis).flatMap({ Int($0) }) { ceiling = min(ceiling ?? vv, vv) }
            let type = value(iType) ?? (flags.isSpeci ? "SPECI" : "METAR")
            report.records.append(AWCMetar(
                station: station,
                raw: raw,
                observedAt: observed,
                reportType: type == "SPECI" ? "SPECI" : "METAR",
                isCorrected: flags.isCorrected || value(iCorrected) == "TRUE",
                isAuto: flags.isAuto || value(iAuto) == "TRUE",
                lat: value(iLat).flatMap(Double.init),
                lon: value(iLon).flatMap(Double.init),
                tempC: value(iTemp).flatMap(Double.init),
                dewpointC: value(iDew).flatMap(Double.init),
                windDirDeg: value(iDir).flatMap { Int($0) },
                windKt: value(iSpeed).flatMap { Int($0) },
                gustKt: value(iGust).flatMap { Int($0) },
                visibilityM: value(iVis).flatMap(statuteMilesToMetres),
                qnhHPa: value(iAltim).flatMap(Double.init).map { ($0 * 33.8639 * 10).rounded() / 10 },
                ceilingFt: ceiling))
        }
        return report
    }

    /// `"10+"` and `"6+"` mean "at least"; the value is kept.
    static func statuteMilesToMetres(_ text: String) -> Int? {
        let t = text.hasSuffix("+") ? String(text.dropLast()) : text
        guard let sm = Double(t) else { return nil }
        return Int((sm * 1609.344).rounded())
    }
}

/// Four letters or digits, starting with a letter: an ICAO location indicator.
public func isICAO(_ s: some StringProtocol) -> Bool {
    let b = Array(s.utf8)
    guard b.count == 4, (0x41 ... 0x5A).contains(b[0]) else { return false }
    return b.allSatisfy { (0x41 ... 0x5A).contains($0) || (0x30 ... 0x39).contains($0) }
}
