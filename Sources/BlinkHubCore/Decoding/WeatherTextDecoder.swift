import Foundation

/// Reads METAR and TAF raw text. Copied from starLOG's BriefingKit (`Decoding/WeatherTextDecoder.swift`,
/// `TafTextDecoder.swift`) and extended for the server (plan §8.2, §17 tasks 4–5).
public enum WeatherTextDecoder {
    /// Tokens that end the observation: what follows is a trend or remarks.
    private static let observationEnd: Set<Substring> = ["NOSIG", "TEMPO", "BECMG", "INTER", "RMK"]

    /// Decodes one METAR or SPECI.
    ///
    /// The time is `observedAt` when given, else the text's `ddhhmmZ` read near `reference`; `nil` when neither gives
    /// one, when the station or time group is missing, or when the report is `NIL`.
    public static func metar(raw: String, observedAt: Date? = nil, reference: Date? = nil) -> DecodedMetar? {
        // A message ends with `=` in bulletins and packages: it is not part of the last group.
        let text = normalised(raw)
        let tokens = text.split(separator: " ")
        var rest = tokens[...]
        var isCorrected = false, isSpeci = false, isAuto = false

        if let first = rest.first, first == "METAR" || first == "SPECI" {
            isSpeci = first == "SPECI"
            rest = rest.dropFirst()
        }
        if rest.first == "COR" { isCorrected = true; rest = rest.dropFirst() }

        guard let station = rest.popFirst(), isStation(station) else { return nil }
        guard let timeGroup = rest.popFirst(),
              let match = timeGroup.wholeMatch(of: #/(\d{2})(\d{2})(\d{2})Z/#) else { return nil }
        // `COR` may also follow `AUTO` (`KJFK 260551Z AUTO COR …`).
        while let next = rest.first, next == "COR" || next == "AUTO" {
            if next == "COR" { isCorrected = true } else { isAuto = true }
            rest = rest.dropFirst()
        }

        let observation = Array(rest.prefix { !observationEnd.contains($0) })
        guard !observation.contains("NIL") else { return nil }
        let after = rest.dropFirst(observation.count)
        let remarksStart = after.firstIndex(of: "RMK")
        let trendTokens = remarksStart.map { after[after.startIndex ..< $0] } ?? after[...]
        let remarkTokens = remarksStart.map { after[after.index(after: $0)...] }

        let time: Date
        if let observedAt {
            time = observedAt
        } else if let reference, let day = Int(match.1), let hour = Int(match.2), let minute = Int(match.3),
                  let resolved = ReportTime.resolve(day: day, hour: hour, minute: minute, near: reference) {
            time = resolved
        } else {
            return nil
        }

        var report = DecodedMetar(
            station: String(station), raw: text, observedAt: time, isSpeci: isSpeci, isCorrected: isCorrected,
            isAuto: isAuto, weather: conditions(observation.filter { $0 != "AUTO" }), rvr: [],
            trend: trendTokens.isEmpty ? nil : trendTokens.joined(separator: " "),
            remarks: remarkTokens.flatMap { $0.isEmpty ? nil : $0.joined(separator: " ") })
        for token in observation {
            if let t = token.wholeMatch(of: #/(M?\d{2})/(M?\d{2})?/#) {
                report.temperatureC = celsius(t.1)
                report.dewpointC = t.2.flatMap(celsius)
            } else if let q = token.wholeMatch(of: #/Q(\d{4})/#) {
                report.qnhHPa = Int(q.1)
            } else if let a = token.wholeMatch(of: #/A(\d{4})/#), let hundredths = Int(a.1) {
                let inches = Double(hundredths) / 100
                report.altimeterInHg = inches
                if report.qnhHPa == nil { report.qnhHPa = Int((inches * 33.8639).rounded()) }
            } else if let r = rvr(token) {
                report.rvr.append(r)
            }
        }
        return report
    }

    /// Decodes one TAF.
    ///
    /// The issue time is `issuedAt` when given, else the text's `ddhhmmZ` read near `reference`; the validity and
    /// every group time are read near it. `nil` when the station, issue time or validity is missing or unreadable, or
    /// when the TAF is `NIL`. Each group's `weather` holds only that group's own tokens. A change group whose period
    /// cannot be read is dropped with its tokens. Everything from `RMK` on is ignored.
    public static func taf(raw: String, issuedAt: Date? = nil, reference: Date) -> DecodedTaf? {
        var tokens = normalised(raw).split(separator: " ")[...]

        // `TAF`, or a bulletin prefix glued to it (`NZMTAF`). A station such as `LTAF` is told apart by the issue
        // time that follows it.
        if let first = tokens.first, first.hasSuffix("TAF"),
           first == "TAF" || !(tokens.dropFirst().first.map { isIssueTime($0) } ?? false) {
            tokens = tokens.dropFirst()
        }
        let rawText = (["TAF"] + tokens).joined(separator: " ")

        var isAmended = false, isCorrected = false
        while let next = tokens.first, next == "AMD" || next == "COR" {
            if next == "AMD" { isAmended = true } else { isCorrected = true }
            tokens = tokens.dropFirst()
        }
        guard let station = tokens.popFirst(), isStation(station) else { return nil }
        guard let timeGroup = tokens.popFirst(), isIssueTime(timeGroup) else { return nil }
        let issued: Date
        if let issuedAt {
            issued = issuedAt
        } else if let match = timeGroup.wholeMatch(of: #/(\d{2})(\d{2})(\d{2})Z/#),
                  let day = Int(match.1), let hour = Int(match.2), let minute = Int(match.3),
                  let resolved = ReportTime.resolve(day: day, hour: hour, minute: minute, near: reference) {
            issued = resolved
        } else {
            return nil
        }
        guard let validityGroup = tokens.popFirst(), let validity = period(validityGroup, near: issued) else {
            return nil
        }

        let body = Array(tokens.prefix { $0 != "RMK" })
        guard !body.contains("NIL") else { return nil }
        let cancelled = body.contains("CNL")
        return DecodedTaf(station: String(station), raw: rawText, issuedAt: issued, validFrom: validity.from,
                          validTo: validity.to,
                          groups: cancelled ? [] : changeGroups(body, validFrom: validity.from, validTo: validity.to),
                          isAmended: isAmended, isCorrected: isCorrected, isCancelled: cancelled)
    }

    /// Decodes the weather tokens of one observation or TAF group. Unknown tokens are ignored.
    public static func conditions(_ tokens: [Substring]) -> DecodedWeather {
        var weather = DecodedWeather()
        var index = tokens.startIndex
        while index < tokens.endIndex {
            let token = tokens[index]
            let next = tokens.index(after: index) < tokens.endIndex ? tokens[tokens.index(after: index)] : nil
            index += 1

            if let wind = token.wholeMatch(of: #/(\d{3}|VRB)(\d{2,3})(?:G(\d{2,3}))?(KT|MPS)/#) {
                // The group is the whole wind: direction, VRB, speed and gust together.
                let factor = wind.4 == "MPS" ? 1.94384 : 1
                let knots = { (value: Substring) in Int((Double(value)! * factor).rounded()) }
                weather.windVariable = wind.1 == "VRB"
                weather.windFromDeg = weather.windVariable ? nil : Int(wind.1)
                weather.windKt = knots(wind.2)
                weather.gustKt = wind.3.map(knots)
            } else if token == "/////KT" || token == "/////MPS" {
                continue
            } else if token == "CAVOK" {
                weather.cavok = true
                weather.visibilityM = 9999
                weather.cloudsReported = true
            } else if let visibility = token.wholeMatch(of: #/(\d{4})(?:NDV)?/#) {
                if weather.visibilityM == nil { weather.visibilityM = Int(visibility.1) }
            } else if token == "P6SM" {
                if weather.visibilityM == nil { weather.visibilityM = 9999 }
            } else if let miles = statuteMiles(token, next: next) {
                if weather.visibilityM == nil { weather.visibilityM = metres(statuteMiles: miles.value) }
                if miles.usedNext { index += 1 }
            } else if let layer = token.wholeMatch(of: #/(FEW|SCT|BKN|OVC)(\d{3}|///)(CB|TCU|///)?/#) {
                weather.cloudsReported = true
                let base = Int(layer.2).map { $0 * 100 }
                weather.layers.append(CloudLayer(cover: String(layer.1), baseFt: base,
                                                 type: layer.3.flatMap { $0 == "///" ? nil : String($0) }))
                guard layer.1 == "BKN" || layer.1 == "OVC" else { continue }
                if let base {
                    weather.ceilingFt = min(weather.ceilingFt ?? .max, base)
                } else {
                    weather.ceilingUnknown = true
                }
            } else if let vertical = token.wholeMatch(of: #/VV(\d{3}|///)/#) {
                weather.cloudsReported = true
                let base = Int(vertical.1).map { $0 * 100 }
                weather.layers.append(CloudLayer(cover: "VV", baseFt: base))
                if let base {
                    weather.ceilingFt = min(weather.ceilingFt ?? .max, base)
                } else {
                    weather.ceilingUnknown = true
                }
            } else if token == "//////" {
                weather.cloudsReported = true
                weather.ceilingUnknown = true
            } else if token.wholeMatch(of: #/(?:///|//////)(?:CB|TCU)/#) != nil {
                weather.cloudsReported = true
            } else if ["NSC", "SKC", "CLR", "NCD"].contains(token) {
                weather.cloudsReported = true
            } else if token == "NSW" {
                weather.phenomena = ["NSW"]
            } else if isPhenomenon(token) {
                weather.phenomena.append(String(token))
            }
        }
        return weather
    }

    // MARK: - Helpers

    private static func normalised(_ raw: String) -> String {
        var text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = text.last, last == "=" || last == " " { text.removeLast() }
        return text
    }

    private static func isStation(_ token: Substring) -> Bool {
        token.count == 4 && token.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    private static func celsius(_ text: Substring) -> Int? {
        text.hasPrefix("M") ? Int(text.dropFirst()).map { -$0 } : Int(text)
    }

    /// `R16/0600`, `R34L/P2000`, `R06/0400V0800U`, `R27/2600FT/D`.
    private static func rvr(_ token: Substring) -> RunwayVisualRange? {
        guard let m = token.wholeMatch(of: #/R(\d{2}[LCR]?)/([PM])?(\d{4})(?:V([PM])?(\d{4}))?(FT)?/?([UDN])?/#),
              let low = Int(m.3)
        else { return nil }
        let factor = m.6 == nil ? 1.0 : 0.3048
        func metres(_ v: Int) -> Int { Int((Double(v) * factor).rounded()) }
        return RunwayVisualRange(runway: String(m.1), metres: metres(low), maxMetres: m.5.flatMap { Int($0) }.map(metres),
                                 bound: m.2.map(String.init), tendency: m.7.map(String.init))
    }

    /// `nSM`, `n/dSM`, `Mn/dSM`, or a whole number followed by `n/dSM` (`1 1/2SM`).
    private static func statuteMiles(_ token: Substring, next: Substring?) -> (value: Double, usedNext: Bool)? {
        // Digits are bounded: real groups never need more, and a bounded value cannot overflow.
        if let whole = token.wholeMatch(of: #/M?(\d{1,2})SM/#) { return (Double(whole.1)!, false) }
        if let fraction = token.wholeMatch(of: #/M?(\d{1,2})/(\d{1,2})SM/#) {
            let denominator = Double(fraction.2)!
            return denominator > 0 ? (Double(fraction.1)! / denominator, false) : nil
        }
        if token.wholeMatch(of: #/\d{1,2}/#) != nil, let next,
           let fraction = next.wholeMatch(of: #/(\d{1,2})/(\d{1,2})SM/#), let denominator = Double(fraction.2),
           denominator > 0 {
            return (Double(token)! + Double(fraction.1)! / denominator, true)
        }
        return nil
    }

    /// Statute miles in metres, rounded and capped at 9999; never traps on a non-finite or huge value.
    private static func metres(statuteMiles miles: Double) -> Int? {
        let metres = (miles * 1609.344).rounded()
        guard metres.isFinite, metres >= 0 else { return nil }
        return Int(min(metres, 9999))
    }

    /// A present-weather group: optional intensity or `VC`, optional descriptor, up to three phenomena, and something
    /// beyond the sign.
    private static func isPhenomenon(_ token: Substring) -> Bool {
        guard let match = token.wholeMatch(
            of: #/(\+|-|VC)?((?:MI|PR|BC|DR|BL|SH|TS|FZ)?(?:DZ|RA|SN|SG|IC|PL|GR|GS|UP|BR|FG|FU|VA|DU|SA|HZ|PY|PO|SQ|FC|SS|DS){0,3})/#
        ) else { return false }
        return !match.2.isEmpty
    }

    // MARK: - TAF groups

    /// One group while its tokens are collected. `to` is nil for `FM`, whose end is the next `FM` start.
    private struct DraftGroup {
        var kind: TafGroupKind
        var from: Date
        var to: Date?
        var tokens: [Substring] = []
    }

    /// Splits the forecast body into its base group and change groups.
    private static func changeGroups(_ body: [Substring], validFrom: Date, validTo: Date) -> [TafGroup] {
        var drafts = [DraftGroup(kind: .base, from: validFrom, to: validTo)]
        // Set while the tokens of a group whose period could not be read are skipped.
        var dropping = false
        var index = body.startIndex

        while index < body.endIndex {
            let token = body[index]
            index += 1
            guard isGroupMarker(token) else {
                if !dropping { drafts[drafts.count - 1].tokens.append(token) }
                continue
            }

            var kind: TafGroupKind?
            if let from = token.wholeMatch(of: #/FM(\d{2})(\d{2})(\d{2})/#) {
                if let day = Int(from.1), let hour = Int(from.2), let minute = Int(from.3),
                   let start = ReportTime.resolve(day: day, hour: hour, minute: minute, near: validFrom) {
                    drafts.append(DraftGroup(kind: .from, from: start, to: nil))
                    dropping = false
                } else {
                    dropping = true
                }
                continue
            } else if token == "BECMG" {
                kind = .becmg
            } else if token == "TEMPO" || token == "INTER" {
                kind = .tempo
            } else if let prob = token.wholeMatch(of: #/PROB(\d{2})/#), let percent = Int(prob.1) {
                kind = .prob(percent)
                if index < body.endIndex, body[index] == "TEMPO" || body[index] == "INTER" {
                    kind = .probTempo(percent)
                    index += 1
                }
            } else if token.hasPrefix("PROB"), index < body.endIndex, body[index] == "TEMPO" || body[index] == "INTER" {
                // An unreadable `PROB…`: skip it and a `TEMPO` that rides on it.
                index += 1
            }

            // The period follows the marker; without a readable one the group is dropped.
            if let kind, index < body.endIndex, let span = period(body[index], near: validFrom) {
                index += 1
                drafts.append(DraftGroup(kind: kind, from: span.from, to: span.to))
                dropping = false
            } else {
                if index < body.endIndex, isPeriodShaped(body[index]) { index += 1 }
                dropping = true
            }
        }

        return drafts.enumerated().map { offset, draft in
            let to = draft.to
                ?? drafts[(offset + 1)...].first { $0.kind == .from && $0.from > draft.from }?.from
                ?? validTo
            return TafGroup(kind: draft.kind, from: draft.from, to: to, weather: conditions(draft.tokens))
        }
    }

    /// `ddhhmmZ`.
    private static func isIssueTime(_ token: Substring) -> Bool {
        token.wholeMatch(of: #/\d{6}Z/#) != nil
    }

    /// A token that opens a change group: `FM…`, `BECMG`, `TEMPO`, `INTER`, `PROB…`.
    private static func isGroupMarker(_ token: Substring) -> Bool {
        token == "BECMG" || token == "TEMPO" || token == "INTER"
            || token.wholeMatch(of: #/FM\d+/#) != nil || token.wholeMatch(of: #/PROB\d+/#) != nil
    }

    /// Digits around a slash, the shape of a period whether readable or not.
    private static func isPeriodShaped(_ token: Substring) -> Bool {
        token.wholeMatch(of: #/\d+/\d+/#) != nil
    }

    /// A `ddhh/ddhh` period: the start read near `anchor`, the end the candidate closest to the start, which must
    /// come after it.
    private static func period(_ token: Substring, near anchor: Date) -> (from: Date, to: Date)? {
        guard let match = token.wholeMatch(of: #/(\d{2})(\d{2})/(\d{2})(\d{2})/#),
              let startDay = Int(match.1), let startHour = Int(match.2),
              let endDay = Int(match.3), let endHour = Int(match.4),
              let from = ReportTime.resolve(day: startDay, hour: startHour, minute: 0, near: anchor),
              let to = ReportTime.resolve(day: endDay, hour: endHour, minute: 0, near: from),
              to > from else { return nil }
        return (from, to)
    }
}
