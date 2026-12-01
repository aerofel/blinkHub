import Foundation

/// A METAR or SPECI as served (contract §3).
public struct Metar: Codable, Sendable, Equatable {
    public var station: String
    public var raw: String
    public var observedAt: Date
    public var isCorrected: Bool
    public var source: SourceInfo

    public init(station: String, raw: String, observedAt: Date, isCorrected: Bool, source: SourceInfo) {
        self.station = station
        self.raw = raw
        self.observedAt = observedAt
        self.isCorrected = isCorrected
        self.source = source
    }
}
