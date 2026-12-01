import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `blinkhub notam import <file.gz> [--pulled-at <time>]`: applies a full-load file downloaded from the provider, as
/// the feed would, and records it as the last full pull, so that seeding an instance costs no second pull.
struct NotamCommand: AsyncCommandGroup {
    var help: String { "NOTAM administration." }

    var commands: [String: any AnyAsyncCommand] { ["import": NotamImportCommand()] }
}

struct NotamImportCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "file", help: "A full-load file as downloaded (gzip)") var file: String
        @Option(name: "pulled-at", help: "When it was pulled (ISO 8601 UTC); default: the file's build time")
        var pulledAt: String?
    }

    var help: String { "Apply a downloaded full-load file and record it as the last full pull." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let gz: Data
        do { gz = try Data(contentsOf: URL(fileURLWithPath: signature.file)) } catch {
            throw CommandFailure(description: "cannot read \(signature.file)")
        }
        var pulledAt: Date? = nil
        if let text = signature.pulledAt {
            guard let d = ISOTime.parse(text) else { throw CommandFailure(description: "--pulled-at: an ISO 8601 UTC time") }
            pulledAt = d
        }
        let result = try await NotamImport.run(gz, pulledAt: pulledAt, app: context.application)
        context.console.print("\(result.note ?? "full load"): new \(result.stats.new), changed \(result.stats.changed), ended \(result.stats.ended)")
    }
}

enum NotamImport {
    static func run(_ gz: Data, pulledAt: Date?, app: Application) async throws
        -> (stats: WriteStats, note: String?) {
        let db = app.db
        let sql = db as! any SQLDatabase
        let now = app.hub.now
        let started = now()
        let classification = app.hub.config.nms.classifications.first ?? "INTERNATIONAL"
        let runID = try await db.transaction { tx in
            let sql = tx as! any SQLDatabase
            try await sql.raw("""
                INSERT INTO ingestion_run (source_id, feed, started_at, status, error)
                VALUES (\(bind: SourceID.faaNMS), 'notam-full', \(bind: started), 'running', 'import')
                """).run()
            return try await sql.lastInsertID()
        }
        _ = try await NotamState.read(sql)  // creates the feed_state row
        let pulled = pulledAt ?? Gunzip.modificationTime(gz) ?? started
        let ingest = NotamIngest(classification: classification, writer: ProductWriter(database: db, now: now),
                                 runID: runID, now: now)
        do {
            let result = try await NotamFeed.applyFullLoad(gz, ingest: ingest, fetchedAt: pulled, sql: sql)
            let state = try await NotamState.read(sql)
            if state.lastFullPullAt.map({ $0 < pulled }) ?? true { try await NotamState.set("lastFullPullAt", pulled, sql) }
            try await sql.raw("""
                UPDATE ingestion_run SET finished_at = \(bind: now()), status = 'ok', bytes_in = \(bind: gz.count),
                  items_seen = \(bind: result.stats.seen), items_new = \(bind: result.stats.new),
                  items_changed = \(bind: result.stats.changed), items_ended = \(bind: result.stats.ended),
                  window_to = \(bind: result.fileTime), error = \(bind: "import; " + (result.note ?? ""))
                WHERE id = \(bind: runID)
                """).run()
            return (result.stats, result.note)
        } catch {
            try? await sql.raw("""
                UPDATE ingestion_run SET finished_at = \(bind: now()), status = 'failed',
                  error = \(bind: String(String(describing: error).prefix(1000)))
                WHERE id = \(bind: runID)
                """).run()
            throw error
        }
    }
}
