import Foundation

/// Turns a report's `ddhhmm` group, which carries no month or year, into a date (copied from starLOG's BriefingKit).
public enum ReportTime {
    /// The date with that day and time closest to `anchor`, looked for in the anchor's UTC month and the months
    /// before and after (months without that day are skipped). Hour 24 is 00:00 of the next day. `nil` for a day
    /// outside 1…31, an hour above 24 or a minute above 59.
    public static func resolve(day: Int, hour: Int, minute: Int, near anchor: Date) -> Date? {
        guard (1 ... 31).contains(day), (0 ... 24).contains(hour), (0 ... 59).contains(minute) else { return nil }
        let calendar = utcCalendar
        let month = calendar.dateComponents([.year, .month], from: anchor)
        guard let monthStart = calendar.date(from: month) else { return nil }
        let candidates: [Date] = (-1 ... 1).compactMap { offset in
            guard let start = calendar.date(byAdding: .month, value: offset, to: monthStart),
                  let days = calendar.range(of: .day, in: .month, for: start), days.contains(day),
                  let midnight = calendar.date(byAdding: .day, value: day - 1, to: start)
            else { return nil }
            return midnight.addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
        }
        return candidates.min { abs($0.timeIntervalSince(anchor)) < abs($1.timeIntervalSince(anchor)) }
    }

    /// `yyyyMMddHHmm` as a UTC date; nil when a part is out of range.
    public static func full(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date? {
        guard (1 ... 12).contains(month), (1 ... 31).contains(day), (0 ... 24).contains(hour), (0 ... 59).contains(minute)
        else { return nil }
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        guard let date = utcCalendar.date(from: components),
              utcCalendar.component(.day, from: date) == day || hour == 24
        else { return nil }
        return date
    }

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
}
