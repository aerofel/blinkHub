import Vapor

/// Starts the Telegram bot and notifier when the server boots, when a bot token is configured, and announces the
/// start to the operations chat. Each instance needs its own bot: Telegram allows one `getUpdates` consumer per bot.
struct TelegramLifecycle: LifecycleHandler {
    let tasks = TaskBag()

    func didBootAsync(_ app: Application) async throws {
        let services = app.hub
        guard let api = services.telegram else { return }
        let allowed = Set(services.config.telegram.allowedChatIDs)
        let bot = TelegramBot(api: api, database: app.db, allowedChatIDs: allowed, now: services.now,
                              logger: Logger(label: "blinkhub.telegram"))
        let notifier = TelegramNotifier(api: api, database: app.db, allowedChatIDs: allowed, now: services.now,
                                        logger: Logger(label: "blinkhub.telegram.notifier"))
        await tasks.add(Task { await bot.loop() })
        await tasks.add(Task { await notifier.loop() })
        if let ops = services.ops {
            await tasks.add(Task { await ops.send("started") })
        }
        app.logger.info("telegram module started\(allowed.isEmpty ? " (no allow-list: any chat may use it)" : "")")
    }

    func shutdownAsync(_ app: Application) async {
        await tasks.cancelAll()
    }
}
