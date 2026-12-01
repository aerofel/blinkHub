import Foundation

/// A TAF as served (contract §3).
public struct Taf: Codable, Sendable, Equatable {
    public var station: String
    public var raw: String
    public var issuedAt: Date
    public var validFrom: Date
    public var validTo: Date
    public var isAmended: Bool
    public var isCorrected: Bool
    public var isCancelled: Bool
    public var source: SourceInfo

    public init(station: String, raw: String, issuedAt: Date, validFrom: Date, validTo: Date, isAmended: Bool,
                isCorrected: Bool, isCancelled: Bool, source: SourceInfo) {
        self.station = station
        self.raw = raw
        self.issuedAt = issuedAt
        self.validFrom = validFrom
        self.validTo = validTo
        self.isAmended = isAmended
        self.isCorrected = isCorrected
        self.isCancelled = isCancelled
        self.source = source
    }
}
