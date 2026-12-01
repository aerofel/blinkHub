import BlinkHubCore
import Foundation

/// TAFs of the world from `tafs.cache.xml.gz`, every 5 minutes (plan §3.1). The previous TAF of a station is the one
/// the latest superseded; it exists once two issues have been seen.
struct TafFeed: Feed {
    let sourceID = SourceID.noaaAWC
    let name = "taf"
    var schedule = FeedSchedule(interval: .seconds(300))

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        guard let file = try await AWCFile.fetch("tafs.cache.xml.gz", context: context) else { return .notModified }
        let report = try AWCTafXML.parse(file.data)
        let fetchedAt = context.services.now()
        let inputs = report.records.map { Self.input($0, fetchedAt: fetchedAt) }
        let stats = try await context.writer.write(runID: context.runID) { w in
            let outcomes = try await w.upsert(inputs)
            let touched = Set(zip(inputs, outcomes).filter { $0.1.isNewOrChanged }.compactMap { $0.0.locationICAO })
            try await w.keepLatestActive(kind: "taf", sourceID: SourceID.noaaAWC, locations: touched)
            return w.stats
        }
        return FeedOutcome(status: .ok, httpStatus: file.status, bytesIn: file.compressedBytes, stats: stats,
                           validators: file.validators,
                           note: AWCFile.note(rejects: report.rejects.map { ($0.index, $0.reason) }))
    }

    static func input(_ t: AWCTaf, fetchedAt: Date) -> ProductInput {
        let flags = (t.isAmended ? "AMD" : "") + (t.isCorrected ? "COR" : "")
        return ProductInput(
            kind: "taf",
            sourceID: SourceID.noaaAWC,
            naturalKey: "\(t.station)|\(ISOTime.format(t.issuedAt))|\(flags)",
            locationICAO: t.station,
            raw: t.raw,
            issuedAt: t.issuedAt,
            validFrom: t.validFrom,
            validTo: t.validTo,
            fetchedAt: fetchedAt,
            typed: .taf(TafRow(
                station: t.station, issuedAt: t.issuedAt, validFrom: t.validFrom, validTo: t.validTo,
                isAmended: t.isAmended, isCorrected: t.isCorrected, isCancelled: t.isCancelled,
                minVisibilityM: t.minVisibilityM, minCeilingFt: t.minCeilingFt)))
    }
}
