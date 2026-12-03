import BlinkHubCore
import Fluent
import FluentMySQLDriver
import Foundation
import Vapor

/// Sets up the database, middleware, migrations, commands, routes and background tasks of one instance.
func configure(_ app: Application, config: AppConfig, dependencies: Dependencies) async throws {
    app.logger.logLevel = config.logLevel
    app.http.server.configuration.port = config.port

    // MariaDB on loopback (§5.1). TLS is switched off explicitly because the connection never leaves the machine;
    // AppConfig refuses to load when DATABASE_HOST is not a loopback address.
    let mysql = MySQLConfiguration(
        hostname: config.database.host,
        port: config.database.port,
        username: config.database.username,
        password: config.database.password,
        database: config.database.name,
        tlsConfiguration: nil)
    app.databases.use(.mysql(configuration: mysql, maxConnectionsPerEventLoop: 2, connectionPoolTimeout: .seconds(10)),
                      as: .mysql)

    // The wire format: ISO 8601 UTC times with Z (contract §2).
    ContentConfiguration.global.use(encoder: WireJSON.encoder(), for: .json)
    ContentConfiguration.global.use(decoder: WireJSON.decoder(), for: .json)

    // Errors in the contract's shape replace Vapor's default error middleware; validators run inside it.
    app.middleware = Middlewares()
    app.middleware.use(ContractErrorMiddleware(), at: .beginning)
    app.middleware.use(ResponseValidatorsMiddleware())

    let verifier = dependencies.attestRoots.map {
        AppAttestVerifier(roots: $0, allowDevelopment: config.attestAllowDevelopment, now: dependencies.now)
    }
    if verifier == nil {
        app.logger.error("App Attest root certificate unavailable: registration answers 'try later'")
    }
    let live = HTTPUpstream(userAgent: config.userAgent)
    // Telegram is off when no bot token is configured (plan §9.2).
    let telegram: (any TelegramAPI)? = config.telegram.botToken.map {
        dependencies.telegram ?? TelegramBotClient(token: $0, transport: dependencies.transport ?? live)
    }
    let ops = telegram.flatMap { api in
        config.telegram.opsChatID.map {
            OpsAlerter(api: api, chatID: $0, instance: "\(config.version) \(config.publicBaseURL)",
                       logger: Logger(label: "blinkhub.ops"))
        }
    }
    // APNs is off unless switched on (plan §20); keys load from the credentials directory on first use.
    let push: PushService? = config.apns.enabled ? PushService(
        database: app.db,
        client: APNsClient(transport: dependencies.apnsTransport ?? HTTPUpstream(userAgent: config.userAgent),
                           tokens: APNsTokens(), now: dependencies.now),
        keys: APNsKeyStore(database: app.db,
                           credential: dependencies.apnsCredential
                               ?? APNsKeyStore.reader(directory: config.apns.credentialsDirectory),
                           logger: Logger(label: "blinkhub.push")),
        now: dependencies.now, logger: Logger(label: "blinkhub.push")) : nil
    let streams = StreamHub(database: app.db, settings: dependencies.stream)
    if let push { await streams.setRunner(PushDispatcher(service: push, ackGrace: dependencies.stream.ackGrace)) }
    app.hub = HubServices(
        config: config,
        now: dependencies.now,
        upstream: dependencies.upstream ?? live,
        nms: NMSClient(config: config.nms, transport: dependencies.transport ?? live, now: dependencies.now),
        attestVerifier: verifier,
        telegram: telegram,
        ops: ops,
        sigmetCache: SigmetCache(),
        deviceLimiter: RateLimiter(limit: dependencies.deviceRequestsPerMinute, now: dependencies.now),
        addressLimiter: RateLimiter(limit: dependencies.addressRequestsPerMinute, now: dependencies.now),
        streams: streams,
        push: push,
        pushTestLimiter: RateLimiter(limit: 1, now: dependencies.now),
        opsLimiter: RateLimiter(limit: config.ops.requestsPerMinute, now: dependencies.now),
        opsConcurrency: OpsConcurrency())
    app.lifecycle.use(StreamLifecycle())

    Migrations.register(on: app)
    app.asyncCommands.use(AppCommand(), as: "app")
    app.asyncCommands.use(DeviceCommand(), as: "device")
    app.asyncCommands.use(WatchCommand(), as: "watch")
    app.asyncCommands.use(NotamCommand(), as: "notam")
    app.asyncCommands.use(APNsCommand(), as: "apns")
    app.asyncCommands.use(OpsTokenCommand(), as: "ops-token")

    try routes(app)

    if dependencies.startIngestion, isServeCommand(app.environment.arguments) {
        if config.ingestEnabled { app.lifecycle.use(IngestLifecycle()) }
        if telegram != nil { app.lifecycle.use(TelegramLifecycle()) }
    }
}

/// `blinkhub serve …`, or no command at all (Vapor's default command is `serve`).
func isServeCommand(_ arguments: [String]) -> Bool {
    guard arguments.count > 1 else { return true }
    let first = arguments[1]
    return first == "serve" || first.hasPrefix("-")
}
