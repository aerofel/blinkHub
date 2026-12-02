import Foundation

/// How much an event matters to the crew (contract §6).
public enum Significance: String, Codable, Sendable, Equatable, Comparable {
    case info, caution, critical

    public static func < (a: Significance, b: Significance) -> Bool {
        let order: [Significance] = [.info, .caution, .critical]
        return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }
}

/// The subscription's operating limits, used for significance only (contract §5).
public struct WeatherLimits: Codable, Sendable, Equatable {
    public var minCeilingFt: Int?
    public var minVisibilityM: Int?

    public init(minCeilingFt: Int? = nil, minVisibilityM: Int? = nil) {
        self.minCeilingFt = minCeilingFt
        self.minVisibilityM = minVisibilityM
    }
}

/// Ceiling and visibility of one report (for a TAF, the worst over its validity). A nil ceiling means none (no
/// broken or overcast layer); a nil visibility means not reported.
public struct WeatherValues: Sendable, Equatable {
    public var ceilingFt: Int?
    public var visibilityM: Int?

    public init(ceilingFt: Int?, visibilityM: Int?) {
        self.ceilingFt = ceilingFt
        self.visibilityM = visibilityM
    }
}

extension Significance {
    /// A NOTAMN or NOTAMR: `critical` for an aerodrome or runway closure, otherwise `caution`. A closure is a Q-code
    /// with subject `FA` (aerodrome) or `MR` (runway) and condition `LC` (closed), or condition `XX` with `CLSD` or
    /// `CLOSED` in item E. A NOTAMC is `caution`.
    public static func notam(qCode: String?, textE: String?, isCancel: Bool) -> Significance {
        if isCancel { return .caution }
        guard let q = qCode?.uppercased(), q.count == 5, q.hasPrefix("Q") else { return .caution }
        let chars = Array(q)
        let subject = String(chars[1 ... 2]), condition = String(chars[3 ... 4])
        guard subject == "FA" || subject == "MR" else { return .caution }
        if condition == "LC" { return .critical }
        if condition == "XX", let text = textE?.uppercased(),
           text.range(of: #"\bCLSD\b|\bCLOSED\b"#, options: .regularExpression) != nil {
            return .critical
        }
        return .caution
    }

    /// A METAR or TAF: `caution` when the new report lies on the other side of a limit (ceiling or visibility) than
    /// the previous report of the station; a first report counts as crossing when it is below. `info` otherwise and
    /// whenever there are no limits.
    public static func weather(previous: WeatherValues?, current: WeatherValues, limits: WeatherLimits?) -> Significance {
        guard let limits else { return .info }
        func below(_ value: Int?, _ limit: Int?) -> Bool {
            guard let value, let limit else { return false }
            return value < limit
        }
        let checks: [(Int?, Int?, Int?)] = [
            (previous?.ceilingFt, current.ceilingFt, limits.minCeilingFt),
            (previous?.visibilityM, current.visibilityM, limits.minVisibilityM),
        ]
        for (old, new, limit) in checks where limit != nil {
            let nowBelow = below(new, limit)
            let wasBelow = previous == nil ? false : below(old, limit)
            if nowBelow != wasBelow { return .caution }
        }
        return .info
    }

    /// A NOTAM is last-minute when it was published after the flight's briefing package was made.
    public static func isLastMinute(publishedAt: Date, packageCreatedAt: Date?) -> Bool {
        guard let packageCreatedAt else { return false }
        return publishedAt > packageCreatedAt
    }
}
