import Foundation
import Logging
import SQLKit
import Testing
import Vapor

@testable import blinkhub

struct StubFeed: Feed {
    var sourceID = SourceID.noaaAWC
    var name = "stub"
    var schedule = FeedSchedule(interval: .seconds(3600))
    var body: @Sendable (FeedContext) async throws -> FeedOutcome

    func run(_ context: FeedContext) async throws -> FeedOutcome { try await body(context) }
}

struct FeedRunnerTests {
    @Test(arguments: [(0, 120), (1, 15), (2, 30), (3, 60), (6, 480), (7, 900), (12, 900), (100, 900)])
    func `A failure doubles the delay up to a cap and success resets it`(_ failures: Int, _ seconds: Int64) {
        let schedule = FeedSchedule(interval: .seconds(120))
        #expect(schedule.delay(afterFailures: failures) == .seconds(seconds))
    }

    @Test func `The next run is on the next slot of the interval`() {
        let schedule = FeedSchedule(interval: .seconds(120), jitter: .zero)
        let at = Date(timeIntervalSince1970: 1_796_109_330)  // 07:15:30Z; next even two minutes is 07:16:00Z
        #expect(schedule.delayToNextSlot(from: at) == .seconds(30))
    }

    @Test func `Shutdown completes within 5 seconds while a feed sleeps`() async throws {
        try await withTestApp(config: try TestEnvironment.config(["DATABASE_PORT": "1"])) { app in
            let feed = StubFeed { _ in .notModified }
            let runner = FeedRunner(feed: feed, database: app.db, services: app.hub, logger: Logger(label: "test"))
            let bag = TaskBag()
            await bag.add(Task { await runner.loop() })
            try await Task.sleep(for: .milliseconds(200))
            let start = ContinuousClock.now
            await bag.cancelAll()
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }
}

extension DatabaseTests {
    @Suite struct FeedRunnerDatabaseTests {
        struct Failure: Error {}

        @Test func `Each run leaves one ingestion_run row with the right status`() async throws {
            try await withTestApp { app in
                try await TestDatabase.reset(app)
                let results: [Result<FeedOutcome, Failure>] = [
                    .success(FeedOutcome(status: .ok, httpStatus: 200, bytesIn: 10,
                                         validators: Validators(etag: "\"v1\"", lastModified: nil))),
                    .success(.notModified),
                    .failure(Failure()),
                    .success(FeedOutcome(status: .ok, httpStatus: 200)),
                ]
                let counter = Counter()
                let feed = StubFeed { _ in try results[await counter.next()].get() }
                let runner = FeedRunner(feed: feed, database: app.db, services: app.hub, logger: Logger(label: "test"))
                #expect(await runner.runOnce() == 0)
                #expect(await runner.runOnce() == 0)
                #expect(await runner.runOnce() == 1)
                let state = try await runner.state()
                #expect(state.failures == 1)
                #expect(state.validators.etag == "\"v1\"")
                #expect(await runner.runOnce() == 0)

                let sql = app.db as! any SQLDatabase
                let rows = try await sql.raw("SELECT status, finished_at FROM ingestion_run ORDER BY id").all()
                #expect(try rows.map { try $0.decode(column: "status", as: String.self) }
                    == ["ok", "not-modified", "failed", "ok"])
                #expect(try rows.allSatisfy { try $0.decode(column: "finished_at", as: Date?.self) != nil })
                #expect(try await runner.state().failures == 0)
            }
        }
    }
}

actor Counter {
    private var value = 0

    func next() -> Int {
        defer { value += 1 }
        return value
    }
}
