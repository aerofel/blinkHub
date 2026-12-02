import Foundation

/// One VA or TC advisory read from its ICAO Annex 3 text (plan §3.4, §17 task 1).
public struct AdvisoryBulletin: Sendable, Equatable {
    public enum Kind: String, Sendable { case vaa, tca }

    public var kind: Kind
    /// WMO header `TTAAii` (`FVAU04`) and issuing office (`ADRM`).
    public var header: String
    public var issuer: String
    /// The bulletin text: line ends normalised, trailing blank lines and spaces removed.
    public var raw: String
    public var issuedAt: Date
    public var centre: String
    public var subject: String
    public var advisoryNumber: String?
    /// `TEST` or `EXER` when the bulletin says so.
    public var status: String?
    public var position: GeoPoint?
    public var region: String?
    public var areas: [AdvisoryArea] = []
    public var track: [AdvisoryTrackPoint] = []
    public var movement: String?
    public var intensityChange: String?
    public var pressureHPa: Int?
    public var maxWindKt: Int?
    public var remarks: String?
    public var nextAt: Date?
    public var isFinal = false

    /// Test, exercise and service messages: `STATUS: TEST`, `STATUS: EXER`, a subject `TEST …`, or a VAAC's
    /// `VOLCANO: USER MESSAGE` (a notice to users, not an advisory).
    public var isTest: Bool {
        status != nil || subject == "TEST" || subject.hasPrefix("TEST ") || subject == "USER MESSAGE"
    }

    /// `<issuer>-<header>-<yyyyMMddTHHmmZ>`.
    public var wireID: String {
        let iso = ISOTime.format(issuedAt)  // 2026-12-01T02:03:00Z
        let compact = iso.prefix(16).replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ":", with: "")
        return "\(issuer)-\(header)-\(compact)Z"
    }

    /// The last forecast time when it is later than issue + 6 h, otherwise issue + 18 h (VAA) or 24 h (TCA).
    public var validTo: Date {
        let forecasts = areas.filter { $0.step != "obs" }.compactMap(\.validAt) + track.compactMap(\.validAt)
        if let last = forecasts.max(), last >= issuedAt.addingTimeInterval(6 * 3600) { return last }
        return issuedAt.addingTimeInterval(kind == .vaa ? 18 * 3600 : 24 * 3600)
    }

    /// Every coordinate of the bulletin: position, area polygons and track.
    public var points: [GeoPoint] {
        var all = position.map { [$0] } ?? []
        for area in areas { all += (area.polygon ?? []).map { GeoPoint(lat: $0[0], lon: $0[1]) } }
        for point in track { if let p = point.position { all.append(GeoPoint(lat: p[0], lon: p[1])) } }
        return all
    }
}

/// Reads VA and TC advisories as published on the NOAA/NWS gateway. The layout varies by centre (plan §17): blank
/// lines, aligned columns, several labels on one line, continuation lines, `+6 HR` / `+6HR` / `+06HR`, a preamble
/// before the advisory line. Unknown labels and lines stay in the raw text and never reject a bulletin.
public enum AdvisoryText {
    public enum Result: Sendable, Equatable {
        case advisory(AdvisoryBulletin)
        /// A bulletin under these headers that is not a VA or TC advisory (a regional outlook, for example).
        case notAdvisory(header: String)
    }

    public enum Failure: Error, Equatable, Sendable {
        case noHeader
        case noIssueTime
    }

    /// `reference` resolves the header's day and time when the text has no `DTG`.
    public static func parse(_ text: String, reference: Date) throws(Failure) -> Result {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0.reversed().drop { $0 == " " || $0 == "\t" }.reversed()) }
        var trimmed = lines.drop { $0.isEmpty }
        while trimmed.last?.isEmpty == true { trimmed = trimmed.dropLast() }
        let raw = trimmed.joined(separator: "\n")
        guard let first = trimmed.first,
              let h = first.firstMatch(of: #/^([A-Z]{4}\d{2})\s+([A-Z]{4})\s+(\d{2})(\d{2})(\d{2})/#)
        else { throw .noHeader }
        let header = String(h.1), issuer = String(h.2)

        let rest = Array(trimmed.dropFirst())
        guard let line = rest.prefix(12).firstIndex(where: {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return t == "VA ADVISORY" || t == "TC ADVISORY"
        }) else { return .notAdvisory(header: header) }
        let kind: AdvisoryBulletin.Kind = rest[line].contains("VA ADVISORY") ? .vaa : .tca
        let fields = Self.fields(rest[(line + 1)...].joined(separator: "\n"))
        func value(_ key: String) -> String? { fields.first { $0.key == key }?.value }

        let issuedAt: Date
        if let dtg = value("DTG"), let d = fullTime(dtg) {
            issuedAt = d
        } else if let d = ReportTime.resolve(day: Int(h.3)!, hour: Int(h.4)!, minute: Int(h.5)!, near: reference) {
            issuedAt = d
        } else {
            throw .noIssueTime
        }

        let centreText = value(kind == .vaa ? "VAAC" : "TCAC") ?? ""
        var b = AdvisoryBulletin(
            kind: kind, header: header, issuer: issuer, raw: raw, issuedAt: issuedAt,
            centre: centreName(centreText.isEmpty ? issuer : centreText),
            subject: String((value(kind == .vaa ? "VOLCANO" : "TC") ?? "UNKNOWN").prefix(120)),
            advisoryNumber: (value("ADVISORY NR") ?? value("NR")).map { String($0.prefix(16)) })
        if let s = value("STATUS"), s != "NIL" { b.status = s.contains("EXER") ? "EXER" : (s.contains("TEST") ? "TEST" : nil) }
        b.region = value("AREA")
        b.remarks = value("RMK").flatMap { $0 == "NIL" ? nil : $0 }
        for key in ["NXT ADVISORY", "NXT MSG", "NEXT MSG"] {
            guard let next = value(key) else { continue }
            b.nextAt = fullTime(next)
            b.isFinal = ["NO FURTHER", "NO MSG", "NOMSG", "FINAL", "NO MORE"].contains { next.contains($0) }
        }

        switch kind {
        case .vaa:
            b.position = value("PSN").flatMap { coordinates($0).first }
            if b.position == GeoPoint(lat: 0, lon: 0) { b.position = nil }  // `PSN: S0000 W00000` in service messages
            for (key, text) in fields {
                if key == "OBS VA CLD" || key == "EST VA CLD" {
                    let time = value(key == "OBS VA CLD" ? "OBS VA DTG" : "EST VA DTG")
                        .flatMap { shortTime($0, near: issuedAt) }
                    b.areas += ashAreas(step: "obs", text: text, validAt: time, issuedAt: issuedAt)
                } else if key.hasPrefix("FCST VA CLD +") {
                    b.areas += ashAreas(step: String(key.dropFirst("FCST VA CLD ".count)), text: text, validAt: nil,
                                        issuedAt: issuedAt)
                }
            }
        case .tca:
            let observed = value("OBS PSN") ?? value("PSN")
            b.position = observed.flatMap { coordinates($0).first }
            let observedAt = observed.flatMap { shortTime($0, near: issuedAt) }
            b.movement = value("MOV").flatMap { $0 == "NIL" ? nil : $0 }
            b.intensityChange = value("INTST CHANGE").flatMap { $0 == "NIL" ? nil : $0 }
            b.pressureHPa = value("C").flatMap { $0.firstMatch(of: #/(\d{3,4})\s*HPA/#) }.flatMap { Int($0.1) }
            b.maxWindKt = value("MAX WIND").flatMap(knots)
            if let cb = value("CB"), cb != "NIL" {
                let polygon = coordinates(cb)
                b.areas.append(AdvisoryArea(
                    step: "obs", validAt: observedAt,
                    topFL: cb.firstMatch(of: #/TOP\s+(?:ABV\s+|BLW\s+)?FL(\d{3})/#).flatMap { Int($0.1) },
                    polygon: polygon.count >= 3 ? ring(polygon) : nil,
                    radiusNM: cb.firstMatch(of: #/WI\s+(\d{1,4})\s*NM/#).flatMap { Int($0.1) }, text: cb))
            }
            var steps: [String] = []
            for (key, _) in fields {
                for prefix in ["FCST PSN ", "FCST MAX WIND "] where key.hasPrefix(prefix) {
                    let step = String(key.dropFirst(prefix.count))
                    if !steps.contains(step) { steps.append(step) }
                }
            }
            for step in steps {
                let psn = value("FCST PSN \(step)") ?? "NIL"
                let wind = value("FCST MAX WIND \(step)")
                let point = AdvisoryTrackPoint(
                    step: step, validAt: shortTime(psn, near: issuedAt), position: coordinates(psn).first.map(pair),
                    maxWindKt: wind.flatMap(knots), text: psn)
                if point.validAt != nil || point.position != nil || point.maxWindKt != nil { b.track.append(point) }
            }
        }
        return .advisory(b)
    }

    // MARK: - Labels

    /// Labels in matching order (longer forms first). `{H}` is a forecast step: `+6 HR`, `+6HR`, `+06HRS`, `+ 6 HR`.
    private static let labels = [
        "STATUS", "DTG", "VAAC", "TCAC", "VOLCANO", "OBS PSN", "PSN", "AREA", "SOURCE ELEV", "SUMMIT ELEV",
        "ADVISORY NR", "NR", "INFO SOURCE", "AVIATION COLOU?R CODE", "ERUPTION DETAILS", "OBS VA DTG", "EST VA DTG",
        "OBS VA CLD", "EST VA CLD", "FCST VA CLD {H}", "FCST PSN {H}", "FCST MAX WIND {H}", "MAX WIND", "INTST CHANGE",
        "CB", "MOV", "TC", "C", "RMK", "NXT ADVISORY", "NXT MSG", "NEXT MSG", "TOO",
    ]
    /// After `RMK`, only these end the remarks.
    private static let closing: Set<String> = ["NXT ADVISORY", "NXT MSG", "NEXT MSG", "TOO"]

    /// The pattern text (a `Regex` is not `Sendable`, so it is compiled per call; bulletins are few).
    private static let labelPattern: String = {
        let alternatives = labels.map {
            $0.replacingOccurrences(of: " ", with: #"\s+"#)
                .replacingOccurrences(of: "{H}", with: #"?\+\s*\d{1,2}\s*HRS?"#)
                .replacingOccurrences(of: #"\s+?\+"#, with: #"\s*\+"#)
        }
        return "(?:^|\\s)(" + alternatives.joined(separator: "|") + ")[ \\t]*:"
    }()

    /// The labelled values of the body, in order. Keys are normalised (`FCST VA CLD +6`); values have their white
    /// space collapsed and a final `=` removed.
    static func fields(_ body: String) -> [(key: String, value: String)] {
        var found: [(key: String, range: Range<String.Index>)] = []
        var inRemarks = false
        for match in body.matches(of: try! Regex(labelPattern)) {
            guard let label = match.output[1].substring else { continue }
            let key = normalisedKey(label)
            if inRemarks, !closing.contains(key) { continue }
            if key == "RMK" { inRemarks = true }
            found.append((key, match.range))
        }
        var out: [(key: String, value: String)] = []
        for (i, f) in found.enumerated() {
            let end = i + 1 < found.count ? found[i + 1].range.lowerBound : body.endIndex
            var text = body[f.range.upperBound ..< end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            while text.hasSuffix("=") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
            out.append((f.key, text))
        }
        return out
    }

    /// `FCST  VA CLD +06 HR` → `FCST VA CLD +6`; other labels with single spaces.
    private static func normalisedKey(_ label: Substring) -> String {
        let words = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let m = words.firstMatch(of: #/^(.*?)\s*\+\s*(\d{1,2})\s*HRS?$/#), let hours = Int(m.2) {
            return "\(m.1) +\(hours)"
        }
        return words.replacingOccurrences(of: "COLOUR", with: "COLOR")
    }

    // MARK: - Values

    /// Names for the centres that give an indicator after `TCAC:`/`VAAC:` or nothing at all.
    private static let centres = [
        "NFFN": "NADI", "KNHC": "MIAMI", "PHFO": "HONOLULU", "ADRM": "DARWIN", "RJTD": "TOKYO", "VIDP": "NEW DELHI",
        "FMEE": "LA REUNION", "NZKL": "WELLINGTON", "KNES": "WASHINGTON", "PAWU": "ANCHORAGE", "CWAO": "MONTREAL",
        "EGRR": "LONDON", "LFPW": "TOULOUSE", "SABM": "BUENOS AIRES",
    ]

    static func centreName(_ text: String) -> String {
        let t = text.uppercased()
        return String((centres[t] ?? (t == "REUNION" ? "LA REUNION" : t)).prefix(32))
    }

    /// `20261201/0203Z`, `202604090100Z`.
    static func fullTime(_ text: String) -> Date? {
        guard let m = text.firstMatch(of: #/(\d{4})(\d{2})(\d{2})/?(\d{2})(\d{2})Z/#) else { return nil }
        return ReportTime.full(year: Int(m.1)!, month: Int(m.2)!, day: Int(m.3)!, hour: Int(m.4)!, minute: Int(m.5)!)
    }

    /// A leading `DD/HHMM[Z]` read near `anchor`.
    static func shortTime(_ text: String, near anchor: Date) -> Date? {
        guard let m = text.firstMatch(of: #/^(\d{2})/(\d{2})(\d{2})Z?(?:\s|$)/#) else { return nil }
        return ReportTime.resolve(day: Int(m.1)!, hour: Int(m.2)!, minute: Int(m.3)!, near: anchor)
    }

    static func knots(_ text: String) -> Int? {
        text.firstMatch(of: #/(\d{2,3})\s*KT/#).flatMap { Int($0.1) }
    }

    /// Every `N0247 E12524` (also `N02 E125`, `N0247E12524`) in order; impossible values are skipped.
    public static func coordinates(_ text: String) -> [GeoPoint] {
        text.matches(of: #/(?:^|[\s-])([NS])(\d{2})(\d{2})?\s*([EW])(\d{3})(\d{2})?(?=[\s-]|$)/#).compactMap { m in
            let latMin = m.3.flatMap { Int($0) } ?? 0, lonMin = m.6.flatMap { Int($0) } ?? 0
            guard let latDeg = Int(m.2), let lonDeg = Int(m.5), latMin < 60, lonMin < 60 else { return nil }
            let lat = Double(latDeg) + Double(latMin) / 60, lon = Double(lonDeg) + Double(lonMin) / 60
            guard lat <= 90, lon <= 180 else { return nil }
            return GeoPoint(lat: m.1 == "S" ? -lat : lat, lon: m.4 == "W" ? -lon : lon)
        }
    }

    /// `[lat, lon]` rounded to four decimals (coordinates are given to the minute).
    public static func pair(_ p: GeoPoint) -> [Double] { [rounded(p.lat), rounded(p.lon)] }

    private static func rounded(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }

    /// An open ring of `[lat, lon]` pairs.
    private static func ring(_ points: [GeoPoint]) -> [[Double]] {
        GeoPolygon(ring: points).ring.map(pair)
    }

    /// The layers of one VA step: `[DD/HHMMZ] SFC/FL150 <coordinates> [MOV W 05KT] [FL150/FL300 <coordinates> …]`.
    /// A step without levels (`NOT AVBL`, `NO VA EXP`) is one area with its text only.
    static func ashAreas(step: String, text: String, validAt: Date?, issuedAt: Date) -> [AdvisoryArea] {
        let time = validAt ?? shortTime(text, near: issuedAt)
        let levels = Array(text.matches(of: #/(?:^|\s)(SFC|FL\d{3})/(FL\d{3})(?=\s|$)/#))
        guard !levels.isEmpty else {
            return [AdvisoryArea(step: step, validAt: time, text: text)]
        }
        return levels.enumerated().map { i, m in
            let end = i + 1 < levels.count ? levels[i + 1].range.lowerBound : text.endIndex
            let part = String(text[m.range.upperBound ..< end])
            let points = coordinates(part)
            let movement = part.firstMatch(of: #/MOV\s+([A-Z]{1,3}\s+\d{1,3}\s*(?:KT|KMH)|STNR)/#).map { String($0.1) }
            return AdvisoryArea(
                step: step, validAt: time, baseFL: m.1 == "SFC" ? 0 : Int(m.1.dropFirst(2)), topFL: Int(m.2.dropFirst(2)),
                polygon: points.count >= 3 ? ring(points) : nil, movement: movement, text: text)
        }
    }
}
