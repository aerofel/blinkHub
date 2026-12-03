import Crypto
import Foundation
import Logging
import NIOCore

/// The APNs environment of a device token: TestFlight and App Store builds use `production`, builds run from Xcode
/// `sandbox` (plan §20).
enum APNsEnvironment: String, Sendable, CaseIterable {
    case production, sandbox

    var host: String {
        switch self {
        case .production: "https://api.push.apple.com"
        case .sandbox: "https://api.sandbox.push.apple.com"
        }
    }
}

/// A token-based signing key (`.p8`). One key serves every app of its team. The key material never leaves memory and
/// is never logged: `description` names the key id only.
struct APNsKey: Sendable, CustomStringConvertible {
    var rowID: UInt16
    var teamID: String
    var keyID: String
    var signer: P256.Signing.PrivateKey

    var description: String { "APNs key \(keyID)" }
}

/// One notification to one device.
struct APNsNotification: Sendable {
    enum PushType: String, Sendable { case alert, background }

    var deviceToken: String
    var topic: String
    var pushType: PushType
    var payload: Data
    var expiration: Date?
    var collapseID: String?

    /// `apns-priority`: 10 for alerts, 5 for background pushes (Apple requires 5 there).
    var priority: Int { pushType == .alert ? 10 : 5 }
}

/// What APNs said, as the dispatcher acts on it (plan §20).
enum APNsOutcome: Sendable, Equatable {
    case sent
    /// `410`, `BadDeviceToken`, `DeviceTokenNotForTopic`: stop pushing to this token. `since`: Apple's timestamp of a
    /// `410` (a token registered after it is not invalid).
    case invalidToken(reason: String, since: Date?)
    /// `429 TooManyRequests`: this device gets too many pushes; back off.
    case deviceThrottled
    /// `5xx`, `TooManyProviderTokenUpdates` or a transport error: back off and retry.
    case retryLater(reason: String)
    /// The provider token was refused after one renewal: the key is unusable for now.
    case keyRefused(reason: String)
    /// Any other refusal (payload, topic): not retried.
    case dropped(reason: String)
}

/// Provider tokens (JWT, ES256) per key, renewed after 45 minutes (Apple: not more often than every 20 minutes, not
/// less often than every 60).
actor APNsTokens {
    static let lifetime: TimeInterval = 45 * 60
    private var cache: [String: (token: String, issuedAt: Date)] = [:]

    func token(for key: APNsKey, now: Date) throws -> String {
        if let c = cache[key.keyID], now.timeIntervalSince(c.issuedAt) < Self.lifetime, c.issuedAt <= now {
            return c.token
        }
        let token = try Self.jwt(key: key, issuedAt: now)
        cache[key.keyID] = (token, now)
        return token
    }

    /// Drops the cached token (after `ExpiredProviderToken`), so the next send signs a new one.
    func invalidate(keyID: String) {
        cache[keyID] = nil
    }

    /// `base64url(header).base64url(claims).base64url(signature)` with header `{"alg":"ES256","kid":…}` and claims
    /// `{"iss":<team id>,"iat":<seconds>}`; the signature is the raw 64-byte r‖s form.
    static func jwt(key: APNsKey, issuedAt: Date) throws -> String {
        let header = #"{"alg":"ES256","kid":"\#(key.keyID)"}"#
        let claims = #"{"iss":"\#(key.teamID)","iat":\#(Int(issuedAt.timeIntervalSince1970))}"#
        let input = base64url(Data(header.utf8)) + "." + base64url(Data(claims.utf8))
        let signature = try key.signer.signature(for: Data(input.utf8))
        return input + "." + base64url(signature.rawRepresentation)
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The APNs HTTP/2 provider API over `HTTPTransport` (the live client negotiates HTTP/2 by ALPN; tests use a fake).
struct APNsClient: Sendable {
    let transport: any HTTPTransport
    let tokens: APNsTokens
    let now: @Sendable () -> Date

    func send(_ n: APNsNotification, key: APNsKey, environment: APNsEnvironment) async -> APNsOutcome {
        let first = await attempt(n, key: key, environment: environment)
        guard case .keyRefused(let reason) = first, ["ExpiredProviderToken", "InvalidProviderToken"].contains(reason)
        else { return first }
        await tokens.invalidate(keyID: key.keyID)
        return await attempt(n, key: key, environment: environment)
    }

    func request(_ n: APNsNotification, token: String, environment: APNsEnvironment) -> OutboundRequest {
        var headers: [(String, String)] = [
            ("authorization", "bearer \(token)"),
            ("apns-topic", n.topic),
            ("apns-push-type", n.pushType.rawValue),
            ("apns-priority", String(n.priority)),
            ("apns-expiration", String(Int(n.expiration?.timeIntervalSince1970 ?? 0))),
            ("content-type", "application/json"),
        ]
        if let id = n.collapseID { headers.append(("apns-collapse-id", String(id.prefix(64)))) }
        return OutboundRequest(method: .POST, url: "\(environment.host)/3/device/\(n.deviceToken)", headers: headers,
                               body: n.payload, maxBytes: 4096, timeout: .seconds(15))
    }

    private func attempt(_ n: APNsNotification, key: APNsKey, environment: APNsEnvironment) async -> APNsOutcome {
        let token: String
        do {
            token = try await tokens.token(for: key, now: now())
        } catch {
            return .keyRefused(reason: "signing failed")
        }
        let response: OutboundResponse
        do {
            response = try await transport.send(request(n, token: token, environment: environment))
        } catch {
            return .retryLater(reason: "transport")
        }
        return Self.outcome(status: response.status, body: response.body)
    }

    struct ErrorBody: Decodable {
        var reason: String?
        var timestamp: Int64?
    }

    /// Apple's status and reason as an outcome.
    static func outcome(status: Int, body: Data) -> APNsOutcome {
        let error = try? JSONDecoder().decode(ErrorBody.self, from: body)
        let reason = error?.reason ?? "HTTP \(status)"
        switch status {
        case 200:
            return .sent
        case 410:
            return .invalidToken(reason: reason,
                                 since: error?.timestamp.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        case 400 where ["BadDeviceToken", "DeviceTokenNotForTopic"].contains(reason):
            return .invalidToken(reason: reason, since: nil)
        case 403:
            return .keyRefused(reason: reason)
        case 429 where reason == "TooManyProviderTokenUpdates":
            return .retryLater(reason: reason)
        case 429:
            return .deviceThrottled
        case 500...:
            return .retryLater(reason: reason)
        default:
            return .dropped(reason: reason)
        }
    }
}
