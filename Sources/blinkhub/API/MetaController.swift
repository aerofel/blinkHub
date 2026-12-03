import BlinkHubCore
import Fluent
import SQLKit
import Vapor

/// `GET /v1/meta` (no authentication): version, optional features, limits, the bundle ids of the accepted apps, the
/// data-source notices and the time each feed last checked its source.
struct MetaController: RouteCollection {
    static let maxIDs = 300

    func boot(routes: any RoutesBuilder) throws {
        routes.get("meta", use: meta)
    }

    func meta(req: Request) async throws -> MetaResponse {
        let s = req.hub
        let apps = (try? await AppModel.query(on: req.db).filter(\.$enabled == true).sort(\.$bundleID).all()) ?? []
        let ages = (try? await FeedAges.read(on: req.db)) ?? [:]
        let feeds = IngestLifecycle.feeds(notams: s.nms != nil).filter { FeedAges.served.contains($0.name) }.map {
            FeedStatus(feed: $0.name, provider: SourceID.provider($0.sourceID), updatedAt: ages[$0.name])
        }
        return MetaResponse(
            version: s.config.version,
            features: ["etag", "digest", "corridor", "advisories", "subscriptions", "stream", "bundles"]
                + (s.nms != nil ? ["notams"] : []) + (s.push != nil ? ["push"] : []),
            limits: .init(maxIDs: Self.maxIDs, requestsPerMinute: s.deviceLimiter.limit),
            apps: apps.map(\.bundleID), feeds: feeds)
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
