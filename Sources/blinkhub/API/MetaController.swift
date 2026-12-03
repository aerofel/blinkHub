import BlinkHubCore
import Fluent
import SQLKit
import Vapor

/// `GET /v1/meta` (no authentication): version, optional features, limits and the bundle ids of the accepted apps.
struct MetaController: RouteCollection {
    static let maxIDs = 300

    func boot(routes: any RoutesBuilder) throws {
        routes.get("meta", use: meta)
    }

    func meta(req: Request) async throws -> MetaResponse {
        let s = req.hub
        let apps = (try? await AppModel.query(on: req.db).filter(\.$enabled == true).sort(\.$bundleID).all()) ?? []
        return MetaResponse(
            version: s.config.version,
            features: ["etag", "digest", "corridor", "advisories", "subscriptions", "stream"]
                + (s.nms != nil ? ["notams"] : []) + (s.push != nil ? ["push"] : []),
            limits: .init(maxIDs: Self.maxIDs, requestsPerMinute: s.deviceLimiter.limit),
            apps: apps.map(\.bundleID))
    }
}

extension MetaResponse: Content {}
extension WeatherResponse: Content {}
extension SigmetsResponse: Content {}
extension ChallengeResponse: Content {}
extension TokenResponse: Content {}
extension ChallengeRequest: Content {}
extension RegisterRequest: Content {}
extension TokenRequest: Content {}
