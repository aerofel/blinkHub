import BlinkHubCore
import Foundation
import NIOCore

/// Why a provider request failed. Descriptions never contain a token, a credential or a content path; they may carry
/// the provider's request id, which its support desk asks for.
enum NMSError: Error, Equatable, CustomStringConvertible {
    case token(status: Int)
    case rateLimited(status: Int, requestID: String?)
    case status(Int, requestID: String?)
    case badAnswer(String)

    var description: String {
        switch self {
        case .token(let s): "NOTAM provider token request answered HTTP \(s)"
        case .rateLimited(let s, let id): "NOTAM provider throttled the request (HTTP \(s))\(Self.suffix(id))"
        case .status(let s, let id): "NOTAM provider answered HTTP \(s)\(Self.suffix(id))"
        case .badAnswer(let m): "NOTAM provider answer unusable: \(m)"
        }
    }

    var httpStatus: Int? {
        switch self {
        case .token(let s), .rateLimited(let s, _), .status(let s, _): s
        case .badAnswer: nil
        }
    }

    private static func suffix(_ id: String?) -> String { id.map { ", request id \($0.prefix(64))" } ?? "" }
}

/// The access token, kept in memory only and renewed after 25 minutes (it lives 30).
actor NMSTokenCache {
    private var token: String?
    private var obtained: Date?
    static let maxAge: TimeInterval = 25 * 60

    func current(now: Date) -> String? {
        guard let token, let obtained, now.timeIntervalSince(obtained) < Self.maxAge else { return nil }
        return token
    }

    func store(_ token: String, at now: Date) {
        self.token = token
        obtained = now
    }

    func invalidate() {
        token = nil
        obtained = nil
    }
}

/// The NOTAM provider (plan §3.3; details in the private note): OAuth client-credentials token, a full load through a
/// content path, and deltas by last-update time. GeoJSON only.
struct NMSClient: Sendable {
    var authURL: String
    var baseURL: String
    var clientID: String
    var clientSecret: String
    var classification: String
    var transport: any HTTPTransport
    var tokens: NMSTokenCache
    var now: @Sendable () -> Date

    static let maxFullLoadBytes = 128 << 20
    static let maxQueryBytes = 64 << 20

    init?(config: AppConfig.NMS, transport: any HTTPTransport, tokens: NMSTokenCache = NMSTokenCache(),
          now: @escaping @Sendable () -> Date) {
        guard config.enabled, let auth = config.authURL, let base = config.baseURL, let id = config.clientID,
              let secret = config.clientSecret
        else { return nil }
        authURL = auth
        baseURL = base
        clientID = id
        clientSecret = secret
        classification = config.classifications.first ?? "INTERNATIONAL"
        self.transport = transport
        self.tokens = tokens
        self.now = now
    }

    /// The whole classification: a request that answers a content path, then the download of that path (it expires
    /// after 5 minutes, so it is fetched at once). Returns the gzip file.
    func fullLoad() async throws -> Data {
        let answer = try await get("\(baseURL)/notams?classification=\(classification)&allowRedirect=false",
                                   maxBytes: 1 << 20)
        let envelope: NMSGeoJSON.Envelope
        do { envelope = try NMSGeoJSON.envelope(answer.body) } catch { throw NMSError.badAnswer(error.description) }
        guard let path = envelope.data?.url, !path.isEmpty else { throw NMSError.badAnswer("no content path") }
        let file = try await get(contentURL(path), maxBytes: Self.maxFullLoadBytes, geoJSON: false,
                                 timeout: .seconds(240))
        return file.body
    }

    /// Everything created, updated or cancelled since `since` (at most 24 hours back), active or not.
    func delta(since: Date) async throws -> Data {
        try await get("\(baseURL)/notams?classification=\(classification)&lastUpdatedDate=\(ISOTime.format(since))",
                      maxBytes: Self.maxQueryBytes, timeout: .seconds(60)).body
    }

    /// The content path is relative: under the API base, or already starting with the API base's path.
    func contentURL(_ path: String) throws -> String {
        guard path.hasPrefix("/"), let base = URL(string: baseURL), let scheme = base.scheme, let host = base.host
        else { throw NMSError.badAnswer("unexpected content path form") }
        let origin = "\(scheme)://\(host)\(base.port.map { ":\($0)" } ?? "")"
        let basePath = base.path
        return !basePath.isEmpty && path.hasPrefix(basePath + "/") ? origin + path : baseURL + path
    }

    // MARK: - Requests

    private func get(_ url: String, maxBytes: Int, geoJSON: Bool = true, timeout: TimeAmount = .seconds(30))
        async throws -> OutboundResponse {
        var renewed = false
        while true {
            let token = try await bearer()
            var headers = [("Authorization", "Bearer \(token)")]
            if geoJSON { headers.append(("nmsResponseFormat", "GEOJSON")) }
            let response = try await transport.send(OutboundRequest(url: url, headers: headers, maxBytes: maxBytes,
                                                                    timeout: timeout))
            let requestID = response.header("x-request-id")
            switch response.status {
            case 200 ..< 300:
                return response
            case 401 where !renewed:
                // Expired or revoked early: one new token, one retry.
                await tokens.invalidate()
                renewed = true
            case 408, 429:
                throw NMSError.rateLimited(status: response.status, requestID: requestID)
            default:
                throw NMSError.status(response.status, requestID: requestID)
            }
        }
    }

    private func bearer() async throws -> String {
        let now = self.now()
        if let token = await tokens.current(now: now) { return token }
        let basic = Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()
        let response = try await transport.send(OutboundRequest(
            method: .POST, url: authURL,
            headers: [("Authorization", "Basic \(basic)"), ("Content-Type", "application/x-www-form-urlencoded")],
            body: Data("grant_type=client_credentials".utf8), maxBytes: 64 << 10))
        guard response.status == 200 else { throw NMSError.token(status: response.status) }
        struct Answer: Decodable { var access_token: String }
        // The answer also names the account; only the token is read, and nothing of it is logged.
        guard let answer = try? JSONDecoder().decode(Answer.self, from: response.body), !answer.access_token.isEmpty
        else { throw NMSError.badAnswer("token answer without access_token") }
        await tokens.store(answer.access_token, at: now)
        return answer.access_token
    }
}
