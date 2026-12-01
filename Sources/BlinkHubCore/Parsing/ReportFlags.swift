/// Flags read from the raw text of a METAR or TAF, which is authoritative over the decoded feed fields.
public struct ReportFlags: Sendable, Equatable {
    public var isSpeci = false
    public var isCorrected = false
    public var isAmended = false
    public var isCancelled = false
    public var isAuto = false

    public init(isSpeci: Bool = false, isCorrected: Bool = false, isAmended: Bool = false, isCancelled: Bool = false,
                isAuto: Bool = false) {
        self.isSpeci = isSpeci
        self.isCorrected = isCorrected
        self.isAmended = isAmended
        self.isCancelled = isCancelled
        self.isAuto = isAuto
    }

    /// METAR / SPECI: `SPECI`, `COR` and `AUTO` before the end of the header (the first group after the time).
    public static func metar(_ raw: String) -> ReportFlags {
        let tokens = raw.split(whereSeparator: \.isWhitespace)
        var flags = ReportFlags()
        flags.isSpeci = tokens.first == "SPECI"
        let header = tokens.prefix(6)
        flags.isCorrected = header.contains("COR")
        flags.isAuto = header.contains("AUTO")
        return flags
    }

    /// TAF: `AMD` and `COR` in the header (up to the validity period); `CNL` anywhere as a group of its own.
    public static func taf(_ raw: String) -> ReportFlags {
        let tokens = raw.split(whereSeparator: \.isWhitespace)
        var flags = ReportFlags()
        let header = tokens.prefix(5)
        flags.isAmended = header.contains("AMD")
        flags.isCorrected = header.contains("COR")
        flags.isCancelled = tokens.contains("CNL")
        return flags
    }
}
