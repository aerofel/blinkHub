import Foundation

/// A NOTAM number: series (one or two letters as published), number and four-digit year. `designator` keeps the
/// published form, `A1437/22` or `VA0967/26`.
public struct NotamDesignator: Sendable, Equatable, Hashable {
    public var series: String
    public var number: Int
    public var year: Int

    public init(series: String, number: Int, year: Int) {
        self.series = series
        self.number = number
        self.year = year
    }

    public var designator: String {
        let n = String(number)
        return "\(series)\(String(repeating: "0", count: max(0, 4 - n.count)))\(n)/\(String(format: "%02d", year % 100))"
    }

    /// `A1437/22`: one or two letters, one to four digits, a slash and two digits.
    public init?(_ text: some StringProtocol) {
        let s = Array(text.utf8)
        var i = 0
        while i < s.count, isLetter(s[i]) { i += 1 }
        let letters = i
        while i < s.count, isDigit(s[i]) { i += 1 }
        let digits = i - letters
        guard (1 ... 2).contains(letters), (1 ... 4).contains(digits), i + 3 == s.count, s[i] == 0x2F,
              isDigit(s[i + 1]), isDigit(s[i + 2]),
              let number = Int(String(decoding: s[letters ..< letters + digits], as: UTF8.self))
        else { return nil }
        series = String(decoding: s[0 ..< letters], as: UTF8.self)
        self.number = number
        year = 2000 + Int(s[i + 1] - 0x30) * 10 + Int(s[i + 2] - 0x30)
    }
}

/// The Q-line: `Q) NFFF/QMRLC/IV/NBO/A/000/999/1745S17826E005`. Every field may be empty.
public struct NotamQLine: Sendable, Equatable {
    public var fir: String?
    public var code: String?
    public var traffic: String?
    public var purpose: String?
    public var scope: String?
    public var lowerFL: Int?
    public var upperFL: Int?
    public var lat: Double?
    public var lon: Double?
    public var radiusNM: Int?

    public init(fir: String? = nil, code: String? = nil, traffic: String? = nil, purpose: String? = nil,
                scope: String? = nil, lowerFL: Int? = nil, upperFL: Int? = nil, lat: Double? = nil, lon: Double? = nil,
                radiusNM: Int? = nil) {
        self.fir = fir
        self.code = code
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

/// A NOTAM in ICAO format, decoded from its text (ICAO Annex 15 / PANS-AIM layout).
public struct ICAONotam: Sendable, Equatable {
    public enum Action: String, Sendable { case new = "N", replace = "R", cancel = "C" }

    public var id: NotamDesignator
    public var action: Action
    /// The NOTAM replaced or cancelled (NOTAMR / NOTAMC).
    public var reference: NotamDesignator?
    public var q: NotamQLine?
    /// Item A: one or more ICAO location indicators.
    public var locations: [String]
    /// Item B.
    public var validFrom: Date?
    /// Item C; nil when permanent or absent (a NOTAMC has none).
    public var validTo: Date?
    public var isPermanent: Bool
    public var isEstimatedEnd: Bool
    /// Item D, E, F and G as published (whitespace normalised at the ends only).
    public var schedule: String?
    public var text: String?
    public var lowerLimit: String?
    public var upperLimit: String?

    public enum Failure: Error, Equatable {
        case noNumberLine
    }

    /// Parses an ICAO NOTAM. Only the number line is required; every other part is optional and left nil when it is
    /// missing or unreadable. A provider header before the number line and an enclosing parenthesis are skipped.
    public static func parse(_ raw: String) throws(Failure) -> ICAONotam {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let chars = Array(text.unicodeScalars)
        guard let head = numberLine(in: chars) else { throw .noNumberLine }

        // Items: Q) A) B) in order after the number line, then E) after B); C) and D) between B) and E); F) and G)
        // after E). Searching in this order keeps an item E containing "C)" or "1)" from being cut.
        var notam = ICAONotam(id: head.id, action: head.action, reference: head.reference, q: nil, locations: [],
                              validFrom: nil, validTo: nil, isPermanent: false, isEstimatedEnd: false)
        let start = head.end
        let q = marker("Q", in: chars, from: start)
        let a = marker("A", in: chars, from: q?.after ?? start)
        let b = a.flatMap { marker("B", in: chars, from: $0.after) }
        let e = marker("E", in: chars, from: b?.after ?? a?.after ?? start)
        let cdEnd = e?.at ?? chars.count
        let c = b.flatMap { marker("C", in: chars, from: $0.after, before: cdEnd) }
        let d = marker("D", in: chars, from: c?.after ?? b?.after ?? cdEnd, before: cdEnd)
        var (f, g): (Marker?, Marker?) = (nil, nil)
        if let e {
            f = lastMarker("F", in: chars, from: e.after)
            g = lastMarker("G", in: chars, from: f?.after ?? e.after)
        }

        func value(_ m: Marker?, until next: [Marker?]) -> String? {
            guard let m else { return nil }
            let end = next.compactMap { $0?.at }.filter { $0 >= m.after }.min() ?? chars.count
            var s = String(String.UnicodeScalarView(chars[m.after ..< end]))
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            // The ICAO message format encloses the NOTAM in parentheses; the last item carries the closing one.
            if head.enclosed, end == chars.count, s.hasSuffix(")") {
                s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return s.isEmpty ? nil : s
        }

        if let qText = value(q, until: [a, b, c, d, e]) { notam.q = parseQLine(qText) }
        if let aText = value(a, until: [b, c, d, e]) {
            notam.locations = aText.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
                .prefix { isICAO($0) && $0 != "PART" }.map { $0 }
        }
        if let bText = value(b, until: [c, d, e]) { notam.validFrom = parseTime(bText) }
        if let cText = value(c, until: [d, e]) {
            let compact = cText.replacingOccurrences(of: " ", with: "")
            if compact.hasPrefix("PERM") || compact.hasPrefix("UFN") {
                notam.isPermanent = true
            } else {
                notam.validTo = parseTime(compact)
                notam.isEstimatedEnd = compact.dropFirst(10).hasPrefix("EST")
            }
        }
        notam.schedule = value(d, until: [e])
        notam.text = value(e, until: [f, g])
        notam.lowerLimit = value(f, until: [g])
        notam.upperLimit = value(g, until: [])
        return notam
    }

    // MARK: - Pieces

    struct Marker {
        var letter: Character
        var at: Int  // index of the letter
        var after: Int  // index after ")"
    }

    /// `A1437/22 NOTAMR A1400/22` anywhere in the text (a provider header may come first), optionally after "(".
    static func numberLine(in s: [Unicode.Scalar])
        -> (id: NotamDesignator, action: Action, reference: NotamDesignator?, end: Int, enclosed: Bool)? {
        let words = tokens(s)
        for (i, w) in words.enumerated() {
            var word = w.text
            let enclosed = word.hasPrefix("(")
            if enclosed { word.removeFirst() }
            guard let id = NotamDesignator(word), i + 1 < words.count else { continue }
            let kind = words[i + 1].text
            guard kind.count == 6, kind.hasPrefix("NOTAM"), let action = Action(rawValue: String(kind.last!)) else {
                continue
            }
            var end = words[i + 1].end
            var reference: NotamDesignator? = nil
            if action != .new, i + 2 < words.count, let ref = NotamDesignator(words[i + 2].text) {
                reference = ref
                end = words[i + 2].end
            }
            return (id, action, reference, end, enclosed)
        }
        return nil
    }

    static func tokens(_ s: [Unicode.Scalar]) -> [(text: String, end: Int)] {
        var out: [(String, Int)] = []
        var i = 0
        while i < s.count {
            while i < s.count, s[i] == " " || s[i] == "\n" || s[i] == "\t" { i += 1 }
            let start = i
            while i < s.count, s[i] != " ", s[i] != "\n", s[i] != "\t" { i += 1 }
            if i > start { out.append((String(String.UnicodeScalarView(s[start ..< i])), i)) }
            // Only the first lines matter for the number line.
            if out.count > 40 { break }
        }
        return out
    }

    /// The first `X)` at or after `from` (and before `before`) that starts the text or follows a space or a line
    /// break.
    static func marker(_ letter: Character, in s: [Unicode.Scalar], from: Int, before: Int? = nil) -> Marker? {
        let end = min(before ?? s.count, s.count)
        let l = letter.unicodeScalars.first!
        var i = from
        while i + 1 < end {
            if s[i] == l, s[i + 1] == ")", i == 0 || s[i - 1] == " " || s[i - 1] == "\n" || s[i - 1] == "(" {
                return Marker(letter: letter, at: i, after: i + 2)
            }
            i += 1
        }
        return nil
    }

    /// The last `F)` / `G)` after item E whose value is short: these limits close the NOTAM, so the last occurrence
    /// is the item and earlier ones belong to the text.
    static func lastMarker(_ letter: Character, in s: [Unicode.Scalar], from: Int) -> Marker? {
        var found: Marker? = nil
        var i = from
        while let m = marker(letter, in: s, from: i) {
            found = m
            i = m.after
        }
        guard let m = found else { return nil }
        // A limit is a few words: GND, SFC, FL245, 6000M(AGL), UNL.
        let tail = String(String.UnicodeScalarView(s[m.after...]))
        let firstLine = tail.split(separator: "\n", omittingEmptySubsequences: false).first ?? ""
        let limit = (letter == "F" ? firstLine.components(separatedBy: " G)").first! : String(firstLine))
            .trimmingCharacters(in: .whitespaces)
        return limit.count <= 40 ? m : nil
    }

    /// `NFFF/QMRLC/IV/NBO/A/000/999/1745S17826E005`; spaces around fields are ignored.
    static func parseQLine(_ text: String) -> NotamQLine {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func part(_ i: Int) -> String? { i < parts.count && !parts[i].isEmpty ? parts[i] : nil }
        var q = NotamQLine()
        q.fir = part(0).flatMap { isICAO($0) ? $0 : nil }
        q.code = part(1).flatMap { $0.count == 5 && $0.hasPrefix("Q") ? $0 : nil }
        q.traffic = part(2).map { String($0.prefix(4)) }
        q.purpose = part(3).map { String($0.prefix(4)) }
        q.scope = part(4).map { String($0.prefix(4)) }
        q.lowerFL = part(5).flatMap { $0.count == 3 ? Int($0) : nil }
        q.upperFL = part(6).flatMap { $0.count == 3 ? Int($0) : nil }
        if let geo = part(7), let point = parseCoordinates(geo) {
            q.lat = point.lat
            q.lon = point.lon
            q.radiusNM = point.radius
        }
        return q
    }

    /// `1745S17826E005` (degrees and minutes, then a three-digit radius in NM), the radius optional.
    public static func parseCoordinates(_ text: String) -> (lat: Double, lon: Double, radius: Int?)? {
        let s = Array(text.utf8)
        guard s.count >= 11, s[4] == 0x4E || s[4] == 0x53, s[10] == 0x45 || s[10] == 0x57,
              let latD = Int(String(decoding: s[0 ..< 2], as: UTF8.self)),
              let latM = Int(String(decoding: s[2 ..< 4], as: UTF8.self)),
              let lonD = Int(String(decoding: s[5 ..< 8], as: UTF8.self)),
              let lonM = Int(String(decoding: s[8 ..< 10], as: UTF8.self)),
              latD <= 90, latM < 60, lonD <= 180, lonM < 60
        else { return nil }
        let lat = (Double(latD) + Double(latM) / 60) * (s[4] == 0x53 ? -1 : 1)
        let lon = (Double(lonD) + Double(lonM) / 60) * (s[10] == 0x57 ? -1 : 1)
        let radius = s.count >= 14 ? Int(String(decoding: s[11 ..< 14], as: UTF8.self)) : nil
        return (lat, lon, radius)
    }

    /// `YYMMDDHHMM` in UTC, the first ten digits of the item.
    static func parseTime(_ text: String) -> Date? {
        let digits = Array(text.utf8.prefix(10))
        guard digits.count == 10, digits.allSatisfy(isDigit) else { return nil }
        func n(_ i: Int) -> Int { Int(digits[i] - 0x30) * 10 + Int(digits[i + 1] - 0x30) }
        let (y, mo, d, h, mi) = (2000 + n(0), n(2), n(4), n(6), n(8))
        guard (1 ... 12).contains(mo), (1 ... 31).contains(d), h <= 24, mi < 60 else { return nil }
        let days = ISOTime.daysFromCivil(y, mo, d)
        return Date(timeIntervalSince1970: Double(days * 86_400 + h * 3_600 + mi * 60))
    }
}

private func isLetter(_ b: UInt8) -> Bool { (0x41 ... 0x5A).contains(b) }
private func isDigit(_ b: UInt8) -> Bool { (0x30 ... 0x39).contains(b) }
