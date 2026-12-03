import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit

/// When a feed runs: every `interval` on the clock (with a little random jitter), and after a failure sooner, backing
/// off exponentially up to a cap (plan §5.8).
struct FeedSchedule: Sendable, Equatable {
    var interval: Duration
    var jitter: Duration = .seconds(10)
    var retryBase: Duration = .seconds(15)
    var retryCap: Duration = .seconds(900)

    /// The delay after `failures` consecutive failures: `retryBase`, doubled per further failure, at most `retryCap`.
    func delay(afterFailures failures: Int) -> Duration {
        guard failures > 0 else { return interval }
        var d = retryBase
        for _ in 1 ..< min(failures, 32) where d < retryCap { d *= 2 }
        return min(d, retryCap)
    }

    /// Time until the next multiple of `interval` since the epoch, plus jitter.
    func delayToNextSlot(from now: Date) -> Duration {
        let period = Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18
        guard period > 0 else { return .zero }
        let t = now.timeIntervalSince1970
        let next = (t / period).rounded(.down) * period + period
        let jitterSeconds = Double(jitter.components.seconds)
        let extra = jitterSeconds > 0 ? Double.random(in: 0 ... jitterSeconds) : 0
        return .milliseconds(Int64(((next - t) + extra) * 1000))
    }
}

enum RunStatus: String, Sendable {
    case ok
    case notModified = "not-modified"
    case partial
    case failed
}

/// What one feed run reports back to the runner.
struct FeedOutcome: Sendable {
    var status: RunStatus
    var httpStatus: Int? = nil
    var bytesIn: Int? = nil
    var stats = WriteStats()
    /// New validators to store; nil keeps the stored ones.
    var validators: Validators? = nil
    var note: String? = nil

    static let notModified = FeedOutcome(status: .notModified, httpStatus: 304)
}

/// What a feed gets for one run.
struct FeedContext: Sendable {
    var runID: UInt64
    var validators: Validators
    var database: any Database
    var writer: ProductWriter
    var services: HubServices
    var logger: Logger
}

/// One ingestion feed.
protocol Feed: Sendable {
    var sourceID: UInt16 { get }
    var name: String { get }
    var schedule: FeedSchedule { get }
    func run(_ context: FeedContext) async throws -> FeedOutcome
}

/// Runs one feed for ever: an `ingestion_run` row per run, `feed_state` kept up to date, exponential backoff on
/// failure. Cancelling the task ends the loop at once, also while it sleeps.
struct FeedRunner: Sendable {
    let feed: any Feed
    let database: any Database
    let services: HubServices
    let logger: Logger

    func loop() async {
        var failures = (try? await state().failures) ?? 0
        // First run soon after start, spread a little so the feeds do not all start together.
        var delay: Duration = .seconds(Int.random(in: 1 ... 5))
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return  // cancelled
            }
            let before = failures
            failures = await runOnce()
            await services.ops?.feedRan(feed.name, failuresBefore: before, failuresAfter: failures)
            delay = failures == 0
                ? feed.schedule.delayToNextSlot(from: services.now())
                : feed.schedule.delay(afterFailures: failures)
        }
    }

    /// One run. Returns the number of consecutive failures afterwards (0 after a success).
    @discardableResult
    func runOnce() async -> Int {
        let sql = database as! any SQLDatabase
        let started = services.now()
        do {
            let current = try await state()
            let feed = self.feed
            let runID = try await database.transaction { tx in
                let sql = tx as! any SQLDatabase
                try await sql.raw("""
                    INSERT INTO ingestion_run (source_id, feed, started_at, status)
                    VALUES (\(bind: feed.sourceID), \(bind: feed.name), \(bind: started), 'running')
                    """).run()
                return try await sql.lastInsertID()
            }
            let context = FeedContext(runID: runID, validators: current.validators, database: database,
                                      writer: ProductWriter(database: database, now: services.now),
                                      services: services, logger: logger)
            do {
                let outcome = try await feed.run(context)
                let finished = services.now()
                try await sql.raw("""
                    UPDATE ingestion_run SET finished_at = \(bind: finished), status = \(bind: outcome.status.rawValue),
                      http_status = \(bind: outcome.httpStatus), bytes_in = \(bind: outcome.bytesIn),
                      items_seen = \(bind: outcome.stats.seen), items_new = \(bind: outcome.stats.new),
                      items_changed = \(bind: outcome.stats.changed), items_ended = \(bind: outcome.stats.ended),
                      error = \(bind: outcome.note)
                    WHERE id = \(bind: runID)
                    """).run()
                let validators = outcome.validators ?? current.validators
                try await sql.raw("""
                    UPDATE feed_state SET etag = \(bind: validators.etag),
                      last_modified = \(bind: validators.lastModified), last_ok_at = \(bind: finished),
                      consecutive_failures = 0
                    WHERE source_id = \(bind: feed.sourceID) AND feed = \(bind: feed.name)
                    """).run()
                logger.debug("feed \(feed.name): \(outcome.status.rawValue), new \(outcome.stats.new), changed \(outcome.stats.changed)")
                return 0
            } catch {
                let text = String(String(describing: error).prefix(1000))
                logger.warning("feed \(feed.name) failed: \(text)")
                try await sql.raw("""
                    UPDATE ingestion_run SET finished_at = \(bind: services.now()), status = 'failed',
                      http_status = \(bind: (error as? UpstreamError)?.httpStatus ?? (error as? NMSError)?.httpStatus), error = \(bind: text)
                    WHERE id = \(bind: runID)
                    """).run()
                try await sql.raw("""
                    UPDATE feed_state SET consecutive_failures = consecutive_failures + 1
                    WHERE source_id = \(bind: feed.sourceID) AND feed = \(bind: feed.name)
                    """).run()
                return current.failures + 1
            }
        } catch {
            // The database itself failed: nothing could be recorded.
            logger.error("feed \(feed.name): bookkeeping failed: \(String(describing: error).prefix(300))")
            return ((try? await state().failures) ?? 0) + 1
        }
    }

    /// The stored validators and failure count, creating the `feed_state` row on first use.
    func state() async throws -> (validators: Validators, failures: Int) {
        let sql = database as! any SQLDatabase
        try await sql.raw("""
            INSERT IGNORE INTO feed_state (source_id, feed) VALUES (\(bind: feed.sourceID), \(bind: feed.name))
            """).run()
        guard let row = try await sql.raw("""
            SELECT etag, last_modified, consecutive_failures FROM feed_state
            WHERE source_id = \(bind: feed.sourceID) AND feed = \(bind: feed.name)
            """).all().first
        else { return (Validators(), 0) }
        return (Validators(etag: try row.decode(column: "etag", as: String?.self),
                           lastModified: try row.decode(column: "last_modified", as: Date?.self)),
                try row.decode(column: "consecutive_failures", as: Int.self))
    }
}

/// The health of a feed as recorded in `feed_state`.
struct FeedHealth: Sendable {
    var lastOK: Date?
    var failures: Int

    static func read(sourceID: UInt16, feed: String, on database: any Database) async throws -> FeedHealth {
        let sql = database as! any SQLDatabase
        guard let row = try await sql.raw("""
            SELECT last_ok_at, consecutive_failures FROM feed_state
            WHERE source_id = \(bind: sourceID) AND feed = \(bind: feed)
            """).all().first
        else { return FeedHealth(lastOK: nil, failures: 0) }
        return FeedHealth(lastOK: try row.decode(column: "last_ok_at", as: Date?.self),
                          failures: try row.decode(column: "consecutive_failures", as: Int.self))
    }
}

/// The data age of the served feeds (Phase 6): `feed_state.last_ok_at` of each feed, to the minute, by feed name.
/// The daily station list is not a data feed and is left out; a feed that never succeeded is absent.
enum FeedAges {
    static let served: Set<String> = ["metar", "taf", "sigmet", "sigmet-gateway", "advisory", "notam"]

    static func read(on database: any Database) async throws -> [String: Date] {
        let sql = database as! any SQLDatabase
        var result: [String: Date] = [:]
        for row in try await sql.raw("SELECT feed, last_ok_at FROM feed_state WHERE last_ok_at IS NOT NULL").all() {
            let feed = try row.decode(column: "feed", as: String.self)
            guard served.contains(feed) else { continue }
            result[feed] = Notices.minute(try row.decode(column: "last_ok_at", as: Date.self))
        }
        return result
    }

    /// The feeds behind a subscription's products.
    static func read(products: [String], on database: any Database) async throws -> [String: Date] {
        let wanted = Set(products.flatMap(Notices.feeds(product:)))
        return try await read(on: database).filter { wanted.contains($0.key) }
    }
}
