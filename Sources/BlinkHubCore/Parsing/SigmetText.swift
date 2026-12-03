import Foundation

/// A SIGMET bulletin as text, from the NOAA/NWS gateway (`/data/raw/ws`, `wv`, `wc`; plan §21 B), read into the same
/// `AWCSigmet` shape as the AWC feed so that areas, wire ids and storage are shared:
///
/// ```
/// WSAU21 YMMC 030245
/// YMMM SIGMET K05 VALID 030312/030712 YMMC-
/// YMMM MELBOURNE FIR SEV ICE FCST WI S4440 E15450 - S5000 E15730 -
/// S5000 E15250 - S4420 E14910 6000FT/FL190 MOV E 40KT WKN=
/// ```
///
/// The FIR is the indicator that opens the SIGMET line (the AWC feed's `firId`). Areas are the `WI …` polygons; any
/// other description (`N OF LINE …`, `ENTIRE FIR`) leaves the bulletin undrawn, with its text. US domestic convective
/// SIGMETs (`WST`) and empty `NIL` bulletins are not SIGMETs here.
public enum SigmetText {
    public enum Result: Sendable, Equatable {
        case sigmet(AWCSigmet)
        case notSigmet
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case badValidity(String)

        public var description: String {
            switch self {
            case .badValidity(let line): "unreadable validity: \(line)"
            }
        }
    }

    /// Known phenomena (ICAO Annex 3, Table A6-1A), longest first. The first word, when it is a qualifier, becomes
    /// the qualifier; the rest the hazard.
    static let phenomena = [
        "OBSC TSGR", "EMBD TSGR", "FRQ TSGR", "SQL TSGR", "OBSC TS", "EMBD TS", "FRQ TS", "SQL TS",
        "SEV ICE (FZRA)", "SEV ICE", "SEV TURB", "SEV MTW", "HVY DS", "HVY SS", "RDOACT CLD", "VA ERUPTION", "VA CLD",
        "TC",
    ]
    static let qualifiers: Set<String> = ["OBSC", "EMBD", "FRQ", "SQL", "SEV", "HVY"]

    /// Parses one gateway file. `reference` is the file's listed time: day-of-month times are resolved near it.
    public static func parse(_ text: String, reference: Date) throws(Failure) -> Result {
        let cleaned = text.unicodeScalars.filter { $0 == "\n" || $0.value >= 0x20 }.map(String.init).joined()
        let lines = cleaned.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let index = lines.firstIndex(where: { $0.contains(" SIGMET ") && $0.contains(" VALID ") }) else {
            return .notSigmet
        }
        let head = lines[index]
        guard let m = head.firstMatch(
            of: #/^([A-Z]{4}) SIGMET ([A-Z]+ \d{1,2}|[A-Z0-9]{1,4}) VALID (\d{2})(\d{2})(\d{2})/(\d{2})(\d{2})(\d{2})(?: ([A-Z]{4})-?)?/#)
        else { throw .badValidity(head) }
        guard let from = ReportTime.resolve(day: Int(m.3)!, hour: Int(m.4)!, minute: Int(m.5)!, near: reference),
              let toNear = ReportTime.resolve(day: Int(m.6)!, hour: Int(m.7)!, minute: Int(m.8)!, near: from),
              toNear >= from, toNear.timeIntervalSince(from) <= 24 * 3600
        else { throw .badValidity(head) }

        // The WMO header line (`WSAU21 YMMC 030245`) dates the issue.
        // The raw text is the WMO header and the SIGMET itself, without an AWIPS id line (`SIGP0C`).
        var issued: Date? = nil
        var header: [String] = []
        if index > 0, let h = lines[0].firstMatch(of: #/^[A-Z]{4}\d{2} [A-Z]{4} (\d{2})(\d{2})(\d{2})/#) {
            issued = ReportTime.resolve(day: Int(h.1)!, hour: Int(h.2)!, minute: Int(h.3)!, near: reference)
            header = [lines[0]]
        }
        let raw = (header + lines[index...]).joined(separator: "\n")
        let body = lines[(index + 1)...].joined(separator: " ").replacingOccurrences(of: "=", with: " ")

        // FIR name: the words before `FIR`, `UIR`, `FIR/UIR` or `CTA` on the first body line.
        var firName: String? = nil
        if let n = body.firstMatch(of: #/^(?:[A-Z]{4} )?([A-Z][A-Z .'-]*? (?:FIR/UIR|FIR|UIR|CTA))\b/#) {
            firName = String(n.1)
        }
        let phenomenon = phenomena.first { body.range(of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b",
                                                      options: .regularExpression) != nil }
        var qualifier: String? = nil, hazard: String? = phenomenon
        if let p = phenomenon, let space = p.firstIndex(of: " "), qualifiers.contains(String(p[..<space])) {
            qualifier = String(p[..<space])
            hazard = String(p[p.index(after: space)...])
        }
        let observed: Bool? = body.contains(" OBS") ? true : (body.contains(" FCST") ? false : nil)

        return .sigmet(AWCSigmet(
            issuer: m.9.map(String.init), fir: String(m.1), firName: firName, series: String(m.2),
            hazard: hazard, qualifier: qualifier, observed: observed,
            baseFt: levels(body).base, topFt: levels(body).top, issuedAt: issued, validFrom: from, validTo: toNear,
            direction: movement(body).direction, speed: movement(body).speed, change: change(body),
            rings: rings(body), raw: raw))
    }

    /// Every `WI <coordinates>` polygon, as published (the ring may repeat its first point).
    static func rings(_ body: String) -> [[GeoPoint]] {
        let coordinate = #"[NS]\d{2,4}\s*[EW]\d{3,5}"#
        let pattern = "WI\\s+(\(coordinate)(?:\\s*-\\s*\(coordinate))+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = body as NSString
        return regex.matches(in: body, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let points = AdvisoryText.coordinates(ns.substring(with: match.range(at: 1)))
            return points.count >= 3 ? points : nil
        }
    }

    /// Feet: `FL250/350`, `FL250/FL350`, `SFC/FL100`, `6000FT/FL190`, `TOP FL530`, `TOP ABV FL450`, `BLW FL100`.
    static func levels(_ body: String) -> (base: Int?, top: Int?) {
        if let m = body.firstMatch(of: #/\b(SFC|FL(\d{3})|(\d{4,5})FT)/(?:FL)?(\d{3})\b/#) {
            let base: Int? = m.1 == "SFC" ? 0 : (m.2.flatMap { Int($0) }.map { $0 * 100 } ?? m.3.flatMap { Int($0) })
            return (base, Int(m.4).map { $0 * 100 })
        }
        if let m = body.firstMatch(of: #/\bTOP (?:ABV |BLW )?FL(\d{3})\b/#) { return (nil, Int(m.1).map { $0 * 100 }) }
        if let m = body.firstMatch(of: #/\b(?:ABV) FL(\d{3})\b/#) { return (Int(m.1).map { $0 * 100 }, nil) }
        if let m = body.firstMatch(of: #/\bBLW FL(\d{3})\b/#) { return (nil, Int(m.1).map { $0 * 100 }) }
        return (nil, nil)
    }

    /// `MOV NE 15KT`, `MOV NE AT 8 KT`, `STNR` (direction `-`, as in the AWC feed).
    static func movement(_ body: String) -> (direction: String?, speed: String?) {
        if let m = body.firstMatch(of: #/\bMOV ([NSEW]{1,3})(?: AT)? (\d{1,3}) ?KT\b/#) {
            return (String(m.1), String(m.2))
        }
        return body.contains("STNR") ? ("-", nil) : (nil, nil)  // the AWC feed's "-" for stationary
    }

    static func change(_ body: String) -> String? {
        body.firstMatch(of: #/\b(NC|WKN|INTSF)\b/#).map { String($0.1) }
    }
}
