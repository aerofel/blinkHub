import BlinkHubCore
import Foundation

/// The active SIGMETs held in memory, as wire objects with their polygon for the corridor test (plan §15 task 21).
/// Reloaded after each SIGMET ingestion or expiry, and at most a minute old otherwise.
actor SigmetCache {
    struct Entry: Sendable {
        var sigmet: Sigmet
        var polygon: GeoPolygon?
    }

    private var entries: [Entry]?
    private var loadedAt: Date?

    func invalidate() {
        entries = nil
        loadedAt = nil
    }

    func current(now: Date, load: @Sendable () async throws -> [Entry]) async throws -> [Entry] {
        if let entries, let loadedAt, now.timeIntervalSince(loadedAt) < 60 { return entries }
        let fresh = try await load()
        entries = fresh
        loadedAt = now
        return fresh
    }
}
