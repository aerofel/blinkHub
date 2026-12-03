import Vapor

func routes(_ app: Application) throws {
    // Loopback only: Apache does not proxy it (§10.4).
    try app.register(collection: HealthController())

    let v1 = app.grouped("v1")
    try v1.register(collection: MetaController())
    try v1.register(collection: AttestController())

    let authenticated = v1.grouped(BearerAuthenticator(), DeviceSession.guardMiddleware(), DeviceRateLimitMiddleware())
    try authenticated.register(collection: WeatherController())
    try authenticated.register(collection: SigmetController())
    try authenticated.register(collection: NotamController())
    try authenticated.register(collection: AdvisoryController())
    try authenticated.register(collection: SubscriptionController())
    try authenticated.register(collection: DeviceController())
    try authenticated.register(collection: BundleController())
    // The stream: the same authentication, inside a middleware that closes the connection after a refused upgrade.
    try v1.grouped(StreamRefusalMiddleware(), BearerAuthenticator(), DeviceSession.guardMiddleware(),
                   DeviceRateLimitMiddleware())
        .register(collection: StreamController())

    // The operator API, only when switched on (OPS_API_ENABLED); local only.
    if app.hub.config.ops.enabled { try OpsRoutes.register(app) }
}
