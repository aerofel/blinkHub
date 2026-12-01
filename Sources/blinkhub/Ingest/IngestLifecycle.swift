import Vapor

/// Starts the feeds and the housekeeping tasks when the server boots and cancels them on shutdown.
struct IngestLifecycle: LifecycleHandler {
    let tasks = TaskBag()

    static func feeds() -> [any Feed] {
        [MetarFeed(), TafFeed(), SigmetFeed(), StationsFeed()]
    }

    func didBootAsync(_ app: Application) async throws {
        let services = app.hub
        for feed in Self.feeds() {
            let runner = FeedRunner(feed: feed, database: app.db, services: services,
                                    logger: Logger(label: "blinkhub.feed.\(feed.name)"))
            await tasks.add(Task { await runner.loop() })
        }
        let housekeeping = Housekeeping(database: app.db, services: services, logger: Logger(label: "blinkhub.housekeeping"))
        await tasks.add(Task { await housekeeping.loop() })
        app.logger.info("ingestion started: \(Self.feeds().map(\.name).joined(separator: ", "))")
    }

    func shutdownAsync(_ app: Application) async {
        await tasks.cancelAll()
    }
}

/// The background tasks of the process.
actor TaskBag {
    private var tasks: [Task<Void, Never>] = []

    func add(_ task: Task<Void, Never>) {
        tasks.append(task)
    }

    /// Cancels every task and waits for each to end.
    func cancelAll() async {
        let running = tasks
        tasks = []
        for task in running { task.cancel() }
        for task in running { await task.value }
    }
}
