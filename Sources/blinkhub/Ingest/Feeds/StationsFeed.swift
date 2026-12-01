import BlinkHubCore
import Foundation
import SQLKit

/// The station list from `stations.cache.json.gz`, daily, into `location` (kind `station`). Stations are reference
/// data, not products, so they do not go through the product writer.
struct StationsFeed: Feed {
    let sourceID = SourceID.noaaAWC
    let name = "stations"
    var schedule = FeedSchedule(interval: .seconds(86_400), jitter: .seconds(600))

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        guard let file = try await AWCFile.fetch("stations.cache.json.gz", context: context) else {
            return .notModified
        }
        let report = try AWCStationsJSON.parse(file.data)
        let now = context.services.now()
        let sql = context.database as! any SQLDatabase
        for chunk in report.records.chunked(500) {
            var insert = sql.insert(into: "location")
                .columns("kind", "icao", "iata", "name", "country", "lat", "lon", "elevation_m", "has_metar", "has_taf",
                         "source_id", "updated_at")
            for s in chunk {
                insert = insert.values(SQLBind("station"), SQLBind(s.icao), SQLBind(s.iata), SQLBind(s.name),
                                       SQLBind(s.country), SQLBind(s.lat), SQLBind(s.lon), SQLBind(s.elevationM),
                                       SQLBind(s.hasMetar), SQLBind(s.hasTaf), SQLBind(SourceID.noaaAWC), SQLBind(now))
            }
            try await insert.onConflict { conflict in
                conflict
                    .set(excludedValueOf: "iata").set(excludedValueOf: "name").set(excludedValueOf: "country")
                    .set(excludedValueOf: "lat").set(excludedValueOf: "lon").set(excludedValueOf: "elevation_m")
                    .set(excludedValueOf: "has_metar").set(excludedValueOf: "has_taf")
                    .set(excludedValueOf: "updated_at")
            }.run()
        }
        var stats = WriteStats()
        stats.seen = report.records.count
        return FeedOutcome(status: .ok, httpStatus: file.status, bytesIn: file.compressedBytes, stats: stats,
                           validators: file.validators,
                           note: AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) }))
    }
}
