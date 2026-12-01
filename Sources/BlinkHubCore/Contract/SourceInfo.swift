import Foundation

/// Where an item comes from and when blinkHub fetched it.
public struct SourceInfo: Codable, Sendable, Equatable {
    /// `noaa`, `noaa-tg`, `faa-nms` or `blinkhub`.
    public var provider: String
    public var fetchedAt: Date

    public init(provider: String, fetchedAt: Date) {
        self.provider = provider
        self.fetchedAt = fetchedAt
    }
}
