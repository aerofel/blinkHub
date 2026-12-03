import Foundation

/// What kind of APNs push an event deserves (plan §20, contract §7).
public enum PushClass: String, Sendable, Equatable {
    /// `apns-push-type: alert`, time-sensitive: a last-minute or critical NOTAM.
    case alert
    /// `content-available: 1`: any other event of significance `caution` or `critical`.
    case background
    /// `info` events: the next pull has them.
    case none
}

/// An event as the push dispatcher sees it: the stored event without its item, plus the alert text.
public struct PushCandidate: Sendable, Equatable {
    public var seq: UInt64
    public var kind: String
    public var icao: String?
    public var ref: String?
    public var action: String
    public var significance: Significance
    public var lastMinute: Bool
    /// When the matcher wrote the event.
    public var createdAt: Date
    /// For a NOTAM alert: the designator and item E of the item, when there is one.
    public var text: String?

    public init(seq: UInt64, kind: String, icao: String?, ref: String?, action: String, significance: Significance,
                lastMinute: Bool, createdAt: Date, text: String? = nil) {
        self.seq = seq
        self.kind = kind
        self.icao = icao
        self.ref = ref
        self.action = action
        self.significance = significance
        self.lastMinute = lastMinute
        self.createdAt = createdAt
        self.text = text
    }
}

/// The alert of one dispatch pass for one subscription: one event, or several NOTAMs folded into one notification.
public struct AlertPlan: Sendable, Equatable {
    public var title: String
    public var body: String
    /// The NOTAM shown (most significant first); its fields go into the `starlog` key.
    public var event: PushCandidate
    /// `"<icao> <ref>"` for a single NOTAM, so a later alert about the same NOTAM replaces it on screen; nil when
    /// several are folded (a summary must not hide an earlier one).
    public var collapseID: String?
    public var count: Int
}

/// The pushes of one dispatch pass for one subscription.
public struct PushPlan: Sendable, Equatable {
    public var alert: AlertPlan?
    /// The newest event of the pass, when a background push goes out now.
    public var background: PushCandidate?
    /// A background push is owed but the interval has not elapsed: keep it for a later pass.
    public var backgroundOwed: Bool

    public init(alert: AlertPlan? = nil, background: PushCandidate? = nil, backgroundOwed: Bool = false) {
        self.alert = alert
        self.background = background
        self.backgroundOwed = backgroundOwed
    }
}

/// The push rules of plan §20: which events push, how they fold and how often.
public enum PushPolicy {
    /// An event older than this when the dispatcher sees it is left to the next pull.
    public static let staleAfter: TimeInterval = 600
    /// At most one background push per subscription in this interval (the app's own refresh period).
    public static let backgroundInterval: TimeInterval = 900
    /// Alerts per device and rolling hour; beyond that they fold into the next background push.
    public static let alertsPerHour = 12
    /// Characters of NOTAM text in an alert body.
    public static let bodyCharacters = 180

    public static func classify(_ e: PushCandidate) -> PushClass {
        if e.kind == "notam", ["new", "replace", "cancel"].contains(e.action),
           e.lastMinute || e.significance == .critical {
            return .alert
        }
        if e.kind == "subscription.expired" { return .none }
        return e.significance >= .caution ? .background : .none
    }

    /// The plan of one pass.
    /// - Parameters:
    ///   - events: the subscription's events not yet decided, oldest first.
    ///   - owed: a background push was owed by an earlier pass.
    ///   - lastBackgroundAt: the subscription's last background push.
    ///   - alertBudget: alerts the device may still get this hour.
    public static func plan(events: [PushCandidate], now: Date, owed: Bool, lastBackgroundAt: Date?,
                            alertBudget: Int) -> PushPlan {
        let fresh = events.filter { now.timeIntervalSince($0.createdAt) <= staleAfter }
        let alerts = fresh.filter { classify($0) == .alert }
        var wantsBackground = owed || fresh.contains { classify($0) == .background }
        var plan = PushPlan()
        if !alerts.isEmpty {
            if alertBudget > 0 {
                plan.alert = fold(alerts)
            } else {
                wantsBackground = true
            }
        }
        guard wantsBackground, plan.alert == nil else { return plan }
        let due = lastBackgroundAt.map { now.timeIntervalSince($0) >= backgroundInterval } ?? true
        if due, let newest = events.last {
            plan.background = newest
        } else {
            plan.backgroundOwed = true
        }
        return plan
    }

    /// One alert for one or more alert-worthy NOTAM events: critical first, then by sequence.
    public static func fold(_ alerts: [PushCandidate]) -> AlertPlan {
        let ordered = alerts.sorted {
            $0.significance != $1.significance ? $0.significance > $1.significance : $0.seq < $1.seq
        }
        let first = ordered[0]
        let icao = first.icao ?? "?"
        guard ordered.count > 1 else {
            let verb = switch first.action {
            case "replace": "NOTAM replaced"
            case "cancel": "NOTAM cancelled"
            default: "new NOTAM"
            }
            return AlertPlan(title: "\(icao) · \(verb)", body: body(first, more: 0), event: first,
                             collapseID: first.ref.map { "\(icao) \($0)" }, count: 1)
        }
        var places: [String] = []
        for e in ordered { if let p = e.icao, !places.contains(p) { places.append(p) } }
        let title = places.count == 1
            ? "\(icao) · \(ordered.count) NOTAMs"
            : "\(ordered.count) NOTAMs · \(places.prefix(3).joined(separator: ", "))\(places.count > 3 ? " +\(places.count - 3)" : "")"
        return AlertPlan(title: title, body: body(first, more: ordered.count - 1), event: first, collapseID: nil,
                         count: ordered.count)
    }

    /// The NOTAM text (designator and item E), whitespace collapsed, at most `bodyCharacters` characters including
    /// the "(+n more)" suffix.
    public static func body(_ e: PushCandidate, more: Int) -> String {
        let text = e.text ?? "\(e.ref ?? "NOTAM") \(e.action == "cancel" ? "cancelled" : "")"
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let suffix = more > 0 ? " (+\(more) more)" : ""
        return truncate(flat, to: bodyCharacters - suffix.count) + suffix
    }

    /// At most `limit` characters (grapheme clusters), with an ellipsis when cut.
    public static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }
}
