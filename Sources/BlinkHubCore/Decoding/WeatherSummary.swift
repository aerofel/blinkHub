import Foundation

/// One-line plain-text summaries of decoded reports, for chat messages (plan §9.2, §17 task 6). Escaping for a given
/// markup is the caller's job.
public enum WeatherSummary {
    /// `BKN012 OVC030 · -SHRA · 090/12G22KT · vis 4000 m · 27/22 · Q1011 ▼`: sky, weather, wind, visibility,
    /// temperature and dew point, QNH with an arrow against standard pressure (▲▲ above 1023, ▲ above 1013, ▼ below
    /// 1013, ▼▼ below 1003), as the 2020 bot did.
    public static func metar(_ m: DecodedMetar) -> String {
        var parts: [String] = []
        let w = m.weather
        parts.append(sky(w) ?? "sky not reported")
        if !w.phenomena.isEmpty { parts.append(w.phenomena.joined(separator: " ")) }
        if let wind = wind(w) { parts.append(wind) }
        if !w.cavok, let v = w.visibilityM { parts.append(visibility(v)) }
        if let t = m.temperatureC {
            parts.append("\(t)/\(m.dewpointC.map(String.init) ?? "//")")
        }
        if let q = m.qnhHPa {
            let shown = m.altimeterInHg.map { String(format: "A%.2f", $0) } ?? "Q\(q)"
            parts.append(arrow(q).map { "\(shown) \($0)" } ?? shown)
        }
        return parts.joined(separator: " · ")
    }

    /// `valid 02/06Z–03/12Z · worst ceiling 800 ft · worst vis 3000 m · base FEW030`; `cancelled` for a TAF CNL.
    public static func taf(_ t: DecodedTaf) -> String {
        if t.isCancelled { return "cancelled" }
        var parts = ["valid \(dayHour(t.validFrom))–\(dayHour(t.validTo))"]
        let worst = t.worst(from: t.validFrom, to: t.validTo)
        if let c = worst.ceilingFt { parts.append("worst ceiling \(c) ft") }
        if let v = worst.visibilityM { parts.append("worst \(visibility(v))") }
        if let base = t.groups.first, let s = sky(base.weather) { parts.append("base \(s)") }
        return parts.joined(separator: " · ")
    }

    static func sky(_ w: DecodedWeather) -> String? {
        if w.cavok { return "CAVOK" }
        if !w.layers.isEmpty {
            return w.layers.map { "\($0.cover)\($0.baseFt.map { String(format: "%03d", $0 / 100) } ?? "///")\($0.type ?? "")" }
                .joined(separator: " ")
        }
        return w.cloudsReported ? "no cloud" : nil
    }

    static func wind(_ w: DecodedWeather) -> String? {
        guard let kt = w.windKt else { return nil }
        if kt == 0 { return "calm" }
        let direction = w.windVariable ? "VRB" : w.windFromDeg.map { String(format: "%03d", $0) } ?? "///"
        return "\(direction)/\(kt)\(w.gustKt.map { "G\($0)" } ?? "")KT"
    }

    static func visibility(_ metres: Int) -> String {
        metres >= 9999 ? "vis 10 km+" : "vis \(metres) m"
    }

    static func arrow(_ hPa: Int) -> String? {
        if hPa > 1023 { return "▲▲" }
        if hPa > 1013 { return "▲" }
        if hPa < 1003 { return "▼▼" }
        if hPa < 1013 { return "▼" }
        return nil
    }

    private static func dayHour(_ date: Date) -> String {
        let c = ReportTime.utcCalendar.dateComponents([.day, .hour], from: date)
        return String(format: "%02d/%02dZ", c.day!, c.hour!)
    }
}
