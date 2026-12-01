import BlinkHubCore
import Foundation

/// METARs of the world from `metars.cache.csv.gz`, every 2 minutes (plan §3.1).
struct MetarFeed: Feed {
    let sourceID = SourceID.noaaAWC
    let name = "metar"
    var schedule = FeedSchedule(interval: .seconds(120))

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        guard let file = try await AWCFile.fetch("metars.cache.csv.gz", context: context) else { return .notModified }
        let report = try AWCMetarCSV.parse(file.data)
        let fetchedAt = context.services.now()
        let inputs = report.records.map { Self.input($0, fetchedAt: fetchedAt) }
        let stats = try await context.writer.write(runID: context.runID) { w in
            let outcomes = try await w.upsert(inputs)
            let touched = Set(zip(inputs, outcomes).filter { $0.1.isNewOrChanged }.compactMap { $0.0.locationICAO })
            try await w.keepLatestActive(kind: "metar", sourceID: SourceID.noaaAWC, locations: touched)
            return w.stats
        }
        return FeedOutcome(status: .ok, httpStatus: file.status, bytesIn: file.compressedBytes, stats: stats,
                           validators: file.validators,
                           note: AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) }))
    }

    static func input(_ m: AWCMetar, fetchedAt: Date) -> ProductInput {
        ProductInput(
            kind: "metar",
            sourceID: SourceID.noaaAWC,
            naturalKey: "\(m.station)|\(ISOTime.format(m.observedAt))|\(m.isCorrected ? "COR" : "")",
            locationICAO: m.station,
            raw: m.raw,
            issuedAt: m.observedAt,
            validFrom: m.observedAt,
            validTo: nil,
            fetchedAt: fetchedAt,
            typed: .metar(MetarRow(
                station: m.station, observedAt: m.observedAt, reportType: m.reportType, isCorrected: m.isCorrected,
                isAuto: m.isAuto, visibilityM: m.visibilityM, ceilingFt: m.ceilingFt, windDirDeg: m.windDirDeg,
                windKt: m.windKt, gustKt: m.gustKt, tempC: m.tempC, dewpointC: m.dewpointC, qnhHPa: m.qnhHPa)))
    }
}
