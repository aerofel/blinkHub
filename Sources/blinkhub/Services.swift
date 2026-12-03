import Foundation
import Vapor
import X509

/// What tests may replace; production uses the defaults.
struct Dependencies: Sendable {
    /// The clock of every expiry and validity decision.
    var now: @Sendable () -> Date = { Date() }
    /// Outbound HTTP; nil means the live client.
    var upstream: (any Upstream)? = nil
    /// Request/response HTTP for the NOTAM provider and Telegram; nil means the live client.
    var transport: (any HTTPTransport)? = nil
    /// The Telegram Bot API; nil means the live client (used only when `TELEGRAM_BOT_TOKEN` is set).
    var telegram: (any TelegramAPI)? = nil
    /// The trusted App Attest roots; nil when they could not be loaded (registration then answers "try later").
    var attestRoots: [Certificate]? = AppleAppAttestRoot.certificates()
    var deviceRequestsPerMinute = 60
    var addressRequestsPerMinute = 30
    /// Stream timing and limits (plan §20).
    var stream = StreamSettings()
    /// The APNs HTTP/2 transport; nil means the live client (used only when `APNS_ENABLED`).
    var apnsTransport: (any HTTPTransport)? = nil
    /// Reads an APNs key file by credential name; nil means `$CREDENTIALS_DIRECTORY/<name>`.
    var apnsCredential: (@Sendable (String) -> String?)? = nil
    /// Starts the feeds when the command is `serve` and `INGEST_ENABLED` is true.
    var startIngestion = true
}

/// Everything the routes and background tasks share, set once by `configure`.
struct HubServices: Sendable {
    var config: AppConfig
    var now: @Sendable () -> Date
    var upstream: any Upstream
    /// The NOTAM provider, when `NMS_ENABLED` and its settings are present.
    var nms: NMSClient?
    var attestVerifier: AppAttestVerifier?
    /// The Telegram Bot API when `TELEGRAM_BOT_TOKEN` is set; nil means the module is off.
    var telegram: (any TelegramAPI)?
    /// Operations alerts, when Telegram is on and `TELEGRAM_OPS_CHAT_ID` is set.
    var ops: OpsAlerter?
    var sigmetCache: SigmetCache
    var deviceLimiter: RateLimiter
    var addressLimiter: RateLimiter
    /// The open stream sockets; poked after every commit of the subscription lock.
    var streams: StreamHub
    /// APNs, when `APNS_ENABLED`; nil means push is off.
    var push: PushService?
    /// One push test per device and minute.
    var pushTestLimiter: RateLimiter
    /// Operator API: requests per minute and in flight, per service token.
    var opsLimiter: RateLimiter
    var opsConcurrency: OpsConcurrency
}

extension Application {
    private struct ServicesKey: StorageKey {
        typealias Value = HubServices
    }

    var hub: HubServices {
        get {
            guard let s = storage[ServicesKey.self] else { fatalError("configure(_:) has not run") }
            return s
        }
        set { storage[ServicesKey.self] = newValue }
    }
}

extension Request {
    var hub: HubServices { application.hub }
}
