import Foundation
import Logging

/// The configuration of one instance, built once from the environment (plan §11). Values are never logged: the type's
/// description names the database and port only.
struct AppConfig: Sendable, CustomStringConvertible {
    struct Database: Sendable {
        var host: String
        var port: Int
        var name: String
        var username: String
        var password: String
    }

    struct NMS: Sendable {
        var enabled: Bool
        var authURL: String?
        var baseURL: String?
        var clientID: String?
        var clientSecret: String?
        var classifications: [String]
    }

    /// APNs (plan §20). Off unless `APNS_ENABLED=true`. Keys are rows of `apns_key`; their `.p8` files are read from
    /// `CREDENTIALS_DIRECTORY`, which systemd sets for `LoadCredential=`. No key material is ever in the environment.
    struct APNs: Sendable {
        var enabled: Bool
        var credentialsDirectory: String?
    }

    /// The operator API (`/ops/v1`) for trusted local tools: off unless `OPS_API_ENABLED=true`. Loopback only, never
    /// proxied; service tokens (`blinkhub ops-token`), `OPS_REQUESTS_PER_MINUTE` per token (default 120).
    struct Ops: Sendable {
        var enabled: Bool
        var requestsPerMinute: Int
    }

    struct Telegram: Sendable {
        var botToken: String?
        var allowedChatIDs: [Int64]
        var opsChatID: Int64?
    }

    var database: Database
    var port: Int
    var publicBaseURL: String
    var userAgent: String
    var logLevel: Logger.Level
    var ingestEnabled: Bool
    var awcBaseURL: String
    var noaaTGBaseURL: String
    var attestAllowDevelopment: Bool
    var nms: NMS
    var telegram: Telegram
    var apns: APNs
    var ops: Ops
    /// `BLINKHUB_VERSION` from the release's `version.env`, or `dev`.
    var version: String

    var description: String {
        "AppConfig(database: \(database.name)@\(database.host):\(database.port), port: \(port), ingest: \(ingestEnabled))"
    }

    /// A configuration error. The message names the variable, never its value.
    enum ConfigError: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case malformed(String)
        case insecureDatabaseHost

        var description: String {
            switch self {
            case .missing(let name): "missing \(name)"
            case .malformed(let name): "malformed \(name)"
            case .insecureDatabaseHost:
                "DATABASE_HOST must be a loopback address: the database connection runs without TLS"
            }
        }
    }

    static func load(from env: [String: String]) throws(ConfigError) -> AppConfig {
        func required(_ name: String) throws(ConfigError) -> String {
            guard let v = env[name]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else {
                throw .missing(name)
            }
            return v
        }
        func optional(_ name: String) -> String? {
            guard let v = env[name]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        func port(_ name: String) throws(ConfigError) -> Int {
            guard let p = Int(try required(name)), (1 ... 65_535).contains(p) else { throw .malformed(name) }
            return p
        }
        func bool(_ name: String, default value: Bool) throws(ConfigError) -> Bool {
            guard let v = optional(name) else { return value }
            switch v.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: throw .malformed(name)
            }
        }
        func url(_ name: String, default value: String? = nil, required isRequired: Bool = false) throws(ConfigError)
            -> String? {
            let text: String?
            if isRequired {
                text = try required(name)
            } else {
                text = optional(name) ?? value
            }
            guard let v = text else { return nil }
            guard let u = URL(string: v), let scheme = u.scheme, ["http", "https"].contains(scheme), u.host != nil
            else { throw .malformed(name) }
            return v.hasSuffix("/") ? String(v.dropLast()) : v
        }
        func int64List(_ name: String) throws(ConfigError) -> [Int64] {
            guard let v = optional(name) else { return [] }
            var out: [Int64] = []
            for part in v.split(separator: ",") {
                guard let n = Int64(part.trimmingCharacters(in: .whitespaces)) else { throw .malformed(name) }
                out.append(n)
            }
            return out
        }

        let host = try required("DATABASE_HOST")
        let database = Database(
            host: host,
            port: try port("DATABASE_PORT"),
            name: try required("DATABASE_NAME"),
            username: try required("DATABASE_USERNAME"),
            password: try required("DATABASE_PASSWORD"))
        // TLS to the database is off (§5.1): only acceptable when the connection never leaves the machine.
        guard isLoopback(host) else { throw .insecureDatabaseHost }

        let level: Logger.Level
        if let text = optional("LOG_LEVEL") {
            guard let l = Logger.Level(rawValue: text.lowercased()) else { throw .malformed("LOG_LEVEL") }
            level = l
        } else {
            level = .info
        }
        var ops: Int64? = nil
        if let text = optional("TELEGRAM_OPS_CHAT_ID") {
            guard let id = Int64(text) else { throw .malformed("TELEGRAM_OPS_CHAT_ID") }
            ops = id
        }
        var opsRate = 120
        if let text = optional("OPS_REQUESTS_PER_MINUTE") {
            guard let n = Int(text), (1 ... 10_000).contains(n) else { throw .malformed("OPS_REQUESTS_PER_MINUTE") }
            opsRate = n
        }
        let nmsEnabled = try bool("NMS_ENABLED", default: false)
        // The provider settings are required only when the NOTAM module is on.
        func nmsURL(_ name: String) throws(ConfigError) -> String? {
            guard nmsEnabled else { return optional(name) }
            return try url(name, required: true)
        }
        func nmsValue(_ name: String) throws(ConfigError) -> String? {
            guard nmsEnabled else { return optional(name) }
            return try required(name)
        }

        return AppConfig(
            database: database,
            port: try port("BLINKHUB_PORT"),
            publicBaseURL: try url("BLINKHUB_PUBLIC_BASE_URL", required: true)!,
            userAgent: try required("HTTP_USER_AGENT"),
            logLevel: level,
            ingestEnabled: try bool("INGEST_ENABLED", default: true),
            awcBaseURL: try url("AWC_BASE_URL", default: "https://aviationweather.gov")!,
            noaaTGBaseURL: try url("NOAA_TG_BASE_URL", default: "https://tgftp.nws.noaa.gov")!,
            attestAllowDevelopment: try bool("ATTEST_ALLOW_DEVELOPMENT", default: false),
            nms: NMS(
                enabled: nmsEnabled,
                authURL: try nmsURL("NMS_AUTH_URL"),
                baseURL: try nmsURL("NMS_BASE_URL"),
                clientID: try nmsValue("NMS_CLIENT_ID"),
                clientSecret: try nmsValue("NMS_CLIENT_SECRET"),
                classifications: (optional("NMS_CLASSIFICATIONS") ?? "INTERNATIONAL")
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }),
            telegram: Telegram(
                botToken: optional("TELEGRAM_BOT_TOKEN"),
                allowedChatIDs: try int64List("TELEGRAM_ALLOWED_CHAT_IDS"),
                opsChatID: ops),
            apns: APNs(enabled: try bool("APNS_ENABLED", default: false),
                       credentialsDirectory: optional("CREDENTIALS_DIRECTORY")),
            ops: Ops(enabled: try bool("OPS_API_ENABLED", default: false), requestsPerMinute: opsRate),
            version: optional("BLINKHUB_VERSION") ?? "dev")
    }

    /// `localhost`, `::1` and the whole 127.0.0.0/8 range.
    static func isLoopback(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.allSatisfy { UInt8($0) != nil }
    }
}
