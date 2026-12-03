import Foundation
import Testing

@testable import blinkhub

struct AppConfigTests {
    static let password = "s3cret-value-never-logged"

    static let complete: [String: String] = [
        "DATABASE_HOST": "127.0.0.1", "DATABASE_PORT": "3306", "DATABASE_NAME": "blinkhub_test",
        "DATABASE_USERNAME": "blinkhub_test", "DATABASE_PASSWORD": password,
        "BLINKHUB_PORT": "8281", "BLINKHUB_PUBLIC_BASE_URL": "https://hub.example.invalid/test/v1",
        "HTTP_USER_AGENT": "blinkHub/0.0 (+https://example.invalid/contact)",
    ]

    @Test func `A complete environment loads with defaults`() throws {
        let config = try AppConfig.load(from: Self.complete)
        #expect(config.database.port == 3306)
        #expect(config.ingestEnabled)
        #expect(!config.attestAllowDevelopment)
        #expect(config.awcBaseURL == "https://aviationweather.gov")
        #expect(config.logLevel == .info)
        #expect(config.version == "dev")
        #expect(!config.nms.enabled)
        #expect(!config.apns.enabled && config.apns.credentialsDirectory == nil)
        #expect(!config.description.contains(Self.password))
    }

    @Test func `APNs is switched on explicitly and finds keys in the systemd credentials directory`() throws {
        var env = Self.complete
        env["APNS_ENABLED"] = "true"
        env["CREDENTIALS_DIRECTORY"] = "/run/credentials/blinkhub@test.service"
        let config = try AppConfig.load(from: env)
        #expect(config.apns.enabled)
        #expect(config.apns.credentialsDirectory == "/run/credentials/blinkhub@test.service")
    }

    @Test(arguments: ["DATABASE_HOST", "DATABASE_PORT", "DATABASE_NAME", "DATABASE_USERNAME", "DATABASE_PASSWORD",
                      "BLINKHUB_PORT", "BLINKHUB_PUBLIC_BASE_URL", "HTTP_USER_AGENT"])
    func `A missing required variable is named`(_ name: String) {
        var env = Self.complete
        env[name] = nil
        #expect(throws: AppConfig.ConfigError.missing(name)) { try AppConfig.load(from: env) }
        env[name] = "  "
        #expect(throws: AppConfig.ConfigError.missing(name)) { try AppConfig.load(from: env) }
    }

    @Test(arguments: [("DATABASE_PORT", "abc"), ("DATABASE_PORT", "70000"), ("BLINKHUB_PORT", "0"),
                      ("BLINKHUB_PUBLIC_BASE_URL", "not a url"), ("LOG_LEVEL", "loud"), ("INGEST_ENABLED", "maybe"),
                      ("ATTEST_ALLOW_DEVELOPMENT", "2"), ("AWC_BASE_URL", "ftp://x"),
                      ("TELEGRAM_ALLOWED_CHAT_IDS", "1,two"), ("TELEGRAM_OPS_CHAT_ID", "x"),
                      ("APNS_ENABLED", "perhaps")])
    func `A malformed variable is named, never its value`(_ name: String, _ value: String) {
        var env = Self.complete
        env[name] = value
        let error = #expect(throws: AppConfig.ConfigError.malformed(name)) { try AppConfig.load(from: env) }
        #expect(error.map { !"\($0)".contains(value) } ?? false)
    }

    @Test(arguments: ["10.0.0.5", "db.example.invalid", "192.168.1.2"])
    func `A database host that is not loopback refuses to start`(_ host: String) {
        var env = Self.complete
        env["DATABASE_HOST"] = host
        #expect(throws: AppConfig.ConfigError.insecureDatabaseHost) { try AppConfig.load(from: env) }
    }

    @Test(arguments: ["127.0.0.1", "127.0.1.1", "localhost", "::1"])
    func `Loopback database hosts are accepted`(_ host: String) throws {
        var env = Self.complete
        env["DATABASE_HOST"] = host
        #expect(try AppConfig.load(from: env).database.host == host)
    }

    @Test func `The NOTAM provider settings are required only when it is enabled`() {
        var env = Self.complete
        env["NMS_ENABLED"] = "true"
        #expect(throws: AppConfig.ConfigError.missing("NMS_AUTH_URL")) { try AppConfig.load(from: env) }
    }

    @Test func `No error message contains the password`() {
        var env = Self.complete
        env["DATABASE_HOST"] = "10.1.1.1"
        let error = #expect(throws: AppConfig.ConfigError.self) { try AppConfig.load(from: env) }
        #expect(!(error?.description.contains(Self.password) ?? true))
    }
}
