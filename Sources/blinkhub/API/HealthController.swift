import Fluent
import SQLKit
import Vapor

/// `GET /health` for the deploy script on the loopback port: the process is up and the database answers.
struct HealthController: RouteCollection {
    struct Status: Content {
        var status: String
    }

    func boot(routes: any RoutesBuilder) throws {
        routes.get("health", use: health)
    }

    func health(req: Request) async throws -> Response {
        do {
            let sql = req.db as! any SQLDatabase
            try await sql.raw("SELECT 1").run()
            return try await Status(status: "ok").encodeResponse(status: .ok, for: req)
        } catch {
            req.logger.warning("health check: database unavailable")
            return try await Status(status: "unavailable").encodeResponse(status: .serviceUnavailable, for: req)
        }
    }
}
