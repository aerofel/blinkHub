import BlinkHubCore
import Foundation
import SQLKit

/// Volcanic ash and tropical cyclone advisories of every VAAC and TCAC from the NOAA/NWS gateway, every 5 minutes
/// (plan §3.4, §17 task 9).
///
/// The two directory listings carry no validators, so each run reads both and fetches only the files whose listed
/// time changed (times kept in `feed_state.detail`, written in the same transaction as the products). A header can
/// exist twice (plain and AWIPS copy): the latest file per header is read. Files and bulletins older than 48 hours are
/// ignored. An advisory supersedes the earlier active ones of its series: same type, issuer and subject, or same
/// issuer and header.
struct AdvisoryFeed: Feed {
    let sourceID = SourceID.noaaTG
    let name = "advisory"
    var schedule = FeedSchedule(interval: .seconds(300))

    static let directories = ["fv", "fk"]
    static let maxAge: TimeInterval = 48 * 3600
    static let maxListingBytes = 1 << 20
    static let maxFileBytes = 256 << 10

    enum Failure: Error, CustomStringConvertible {
        case emptyListing(String)

        var description: String {
            switch self {
            case .emptyListing(let dir): "the \(dir) listing holds no bulletin files"
            }
        }
    }

    func run(_ context: FeedContext) async throws -> FeedOutcome {
        let services = context.services
        let base = services.config.noaaTGBaseURL
        let now = services.now()
        let sql = context.database as! any SQLDatabase
        let stored = try await Self.storedTimes(sql)

        var bytes = 0
        var listed: [(file: GatewayFile, dir: String)] = []
        for dir in Self.directories {
            guard case .body(let data, _, _) = try await services.upstream.fetch(
                "\(base)/data/raw/\(dir)/", validators: Validators(), maxBytes: Self.maxListingBytes)
            else { continue }
            bytes += data.count
            let files = GatewayListing.parse(String(decoding: data, as: UTF8.self))
            guard !files.isEmpty else { throw Failure.emptyListing(dir) }
            listed += files.map { ($0, dir) }
        }
        let directory = Dictionary(listed.map { ($0.file.name, $0.dir) }, uniquingKeysWith: { a, _ in a })
        let recent = GatewayListing.latestPerHeader(listed.map(\.file))
            .filter { now.timeIntervalSince($0.modified) < Self.maxAge }
        var times: [String: String] = [:]
        for file in recent { times[file.name] = ISOTime.format(file.modified) }
        let changed = recent.filter { stored[$0.name] != times[$0.name] }

        var bulletins: [AdvisoryBulletin] = []
        var rejects: [(index: Int, reason: String)] = []
        for (index, file) in changed.enumerated() {
            let url = "\(base)/data/raw/\(directory[file.name] ?? "fv")/\(file.name)"
            guard case .body(let data, _, _) = try await services.upstream.fetch(
                url, validators: Validators(), maxBytes: Self.maxFileBytes)
            else { continue }
            bytes += data.count
            do {
                switch try AdvisoryText.parse(String(decoding: data, as: UTF8.self), reference: file.modified) {
                case .advisory(let b) where now.timeIntervalSince(b.issuedAt) < Self.maxAge:
                    bulletins.append(b)
                case .advisory, .notAdvisory:
                    continue  // too old, or an outlook / a second part / an extended advisory
                }
            } catch {
                rejects.append((index, "\(file.name): \(error)"))
            }
        }
        // One bulletin per wire id (an AWIPS copy may repeat its plain file).
        var seen = Set<String>()
        let unique = bulletins.filter { seen.insert($0.wireID).inserted }
        let inputs = unique.map { Self.input($0, fetchedAt: now) }

        let detail = String(decoding: try JSONSerialization.data(withJSONObject: times, options: [.sortedKeys]),
                            as: UTF8.self)
        let sourceID = self.sourceID, feedName = self.name
        let stats = try await context.writer.write(runID: context.runID) { w in
            let outcomes = try await w.upsert(inputs)
            for (b, outcome) in zip(unique, outcomes) where outcome.isNewOrChanged {
                try await Self.keepLatestOfSeries(b, in: &w)
            }
            try await w.sql.raw("""
                UPDATE feed_state SET detail = \(bind: detail)
                WHERE source_id = \(bind: sourceID) AND feed = \(bind: feedName)
                """).run()
            return w.stats
        }
        context.logger.debug("advisory: \(recent.count) recent files, \(changed.count) fetched, \(inputs.count) advisories")
        return FeedOutcome(status: .ok, httpStatus: 200, bytesIn: bytes, stats: stats, note: AWCFile.note(rejects: rejects))
    }

    /// The listed time of each file as stored after the last successful run.
    static func storedTimes(_ sql: any SQLDatabase) async throws -> [String: String] {
        guard let row = try await sql.raw("""
            SELECT detail FROM feed_state WHERE source_id = \(bind: SourceID.noaaTG) AND feed = 'advisory'
            """).all().first,
            let text = try row.decode(column: "detail", as: String?.self)
        else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: Data(text.utf8))) ?? [:]
    }

    /// Ends every active advisory of the bulletin's series but the latest (by issue time, then id).
    static func keepLatestOfSeries(_ b: AdvisoryBulletin, in w: inout WriteContext) async throws {
        let rows = try await w.sql.raw("""
            SELECT p.id, a.issued_at FROM product p JOIN advisory a ON a.product_id = p.id
            WHERE p.kind = \(bind: b.kind.rawValue) AND p.status = 'active' AND a.issuer = \(bind: b.issuer)
              AND (a.subject = \(bind: b.subject) OR a.wmo_header = \(bind: b.header))
            ORDER BY a.issued_at DESC, p.id DESC
            """).all()
        let ids = try rows.map { try $0.decode(column: "id", as: UInt64.self) }
        guard let latest = ids.first, ids.count > 1 else { return }
        let at = try rows[0].decode(column: "issued_at", as: Date.self)
        try await w.end(Array(ids.dropFirst()), status: "superseded", at: at, supersededBy: latest)
    }

    /// The decoded parts that have no typed column, kept in `product.attrs`.
    struct Attrs: Codable {
        var region: String?
        var areas: [AdvisoryArea]
        var track: [AdvisoryTrackPoint]
        var movement: String?
        var intensityChange: String?
        var pressureHPa: Int?
        var maxWindKt: Int?
        var remarks: String?
    }

    static func input(_ b: AdvisoryBulletin, fetchedAt: Date) -> ProductInput {
        let attrs = Attrs(region: b.region, areas: b.areas, track: b.track, movement: b.movement,
                          intensityChange: b.intensityChange, pressureHPa: b.pressureHPa, maxWindKt: b.maxWindKt,
                          remarks: b.remarks)
        let attrsJSON = (try? WireJSON.encoder().encode(attrs)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let position = b.position.map(AdvisoryText.pair)
        return ProductInput(
            kind: b.kind.rawValue,
            sourceID: SourceID.noaaTG,
            naturalKey: b.wireID,
            locationICAO: b.issuer,
            raw: b.raw,
            issuedAt: b.issuedAt,
            validFrom: b.issuedAt,
            validTo: b.validTo,
            isTest: b.isTest,
            attrs: attrsJSON,
            geometry: geometry(b),
            bbox: BoundingBox(points: b.points),
            fetchedAt: fetchedAt,
            typed: .advisory(AdvisoryRow(
                wireID: b.wireID, type: b.kind.rawValue, centre: b.centre, issuer: b.issuer, header: b.header,
                subject: b.subject, advisoryNumber: b.advisoryNumber, issuedAt: b.issuedAt, nextAt: b.nextAt,
                isFinal: b.isFinal, positionLat: position?[0], positionLon: position?[1])))
    }

    /// A GeoJSON `GeometryCollection` (`[lon, lat]`) of the area polygons and a `MultiPoint` of the position and track;
    /// nil when the bulletin has no coordinates.
    static func geometry(_ b: AdvisoryBulletin) -> String? {
        var geometries: [[String: Any]] = []
        for area in b.areas {
            guard let ring = area.polygon, let first = ring.first else { continue }
            geometries.append(["type": "Polygon", "coordinates": [(ring + [first]).map { [$0[1], $0[0]] }]])
        }
        let points = (b.position.map { [AdvisoryText.pair($0)] } ?? []) + b.track.compactMap(\.position)
        if !points.isEmpty {
            geometries.append(["type": "MultiPoint", "coordinates": points.map { [$0[1], $0[0]] }])
        }
        guard !geometries.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["type": "GeometryCollection",
                                                                      "geometries": geometries],
                                                     options: [.sortedKeys])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
