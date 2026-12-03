import Vapor

/// The operator API (`/ops/v1`), registered only when `OPS_API_ENABLED=true`. Local only, service token, per-token
/// limits; `read` for the views, `watch` for the named watches. Apache never proxies it (only `/v1/` and
/// `/test/v1/` are proxied), and `OpsLocalOnlyMiddleware` refuses forwarded requests on top of that.
enum OpsRoutes {
    static func register(_ app: Application) throws {
        let ops = app.grouped("ops", "v1")
            .grouped(OpsLocalOnlyMiddleware(), ServiceTokenAuthenticator(), ServiceSession.guardMiddleware(),
                     OpsLimitMiddleware())
        let read = ops.grouped(OpsScopeMiddleware(scope: .read))
        try read.register(collection: OpsStatusController())
        // The read handlers of `/v1`, unchanged (same parameters and answers).
        try read.register(collection: WeatherController())
        try read.register(collection: SigmetController())
        try read.register(collection: NotamController())
        try read.register(collection: AdvisoryController())
        try read.register(collection: OpsNotamSearchController())
        try ops.grouped(OpsScopeMiddleware(scope: .watch)).register(collection: OpsWatchController())
    }
}
