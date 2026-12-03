/// `GET /v1/meta` (plan §6.5): server version, optional features, limits and the accepted apps' bundle ids.
public struct MetaResponse: Codable, Sendable, Equatable {
    public struct Limits: Codable, Sendable, Equatable {
        public var maxIDs: Int
        public var requestsPerMinute: Int

        public init(maxIDs: Int, requestsPerMinute: Int) {
            self.maxIDs = maxIDs
            self.requestsPerMinute = requestsPerMinute
        }
    }

    public var schemaVersion: Int
    public var version: String
    public var features: [String]
    public var limits: Limits
    public var apps: [String]
    /// The data-source notices (Phase 6); answers that carry data name the ones that apply by id.
    public var notices: NoticesBlock
    /// When each feed last checked its source, to the minute (Phase 6).
    public var feeds: [FeedStatus]

    public init(version: String, features: [String], limits: Limits, apps: [String],
                notices: NoticesBlock = Notices.block, feeds: [FeedStatus] = []) {
        self.schemaVersion = 1
        self.version = version
        self.features = features
        self.limits = limits
        self.apps = apps
        self.notices = notices
        self.feeds = feeds
    }
}
