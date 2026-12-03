import Fluent
import Foundation
import SQLKit
import Vapor

/// The authenticated device of a request.
struct DeviceSession: Authenticatable, Sendable {
    var deviceID: UUID
    var tokenID: UUID
    var appID: UInt16
}

/// `Authorization: Bearer <token>`: the SHA-256 of the token is looked up; the token must be unexpired and unrevoked,
/// its device and key unrevoked, and its app enabled. `last_used_at` and `last_seen_at` are written at most once a
/// minute per token.
struct BearerAuthenticator: AsyncBearerAuthenticator {
    func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
        let now = request.hub.now()
        let sql = request.db as! any SQLDatabase
        guard bearer.token.count <= 128, let row = try await sql.raw("""
            SELECT t.id AS token_id, t.expires_at, t.revoked_at AS token_revoked, t.last_used_at,
                   d.id AS device_id, d.app_id, d.revoked_at AS device_revoked,
                   a.enabled AS app_enabled, k.revoked_at AS key_revoked
            FROM device_token t
            JOIN device d ON d.id = t.device_id
            JOIN app a ON a.id = d.app_id
            LEFT JOIN attested_key k ON k.id = d.attested_key_id
            WHERE t.token_sha256 = \(bind: Binary(DeviceCredentials.hash(token: bearer.token)))
            """).all().first
        else { return }
        guard try row.decode(column: "expires_at", as: Date.self) > now,
              try row.decode(column: "token_revoked", as: Date?.self) == nil,
              try row.decode(column: "device_revoked", as: Date?.self) == nil,
              try row.decode(column: "key_revoked", as: Date?.self) == nil,
              try row.decode(column: "app_enabled", as: Bool.self)
        else { return }
        let session = DeviceSession(deviceID: try row.decode(column: "device_id", as: UUID.self),
                                    tokenID: try row.decode(column: "token_id", as: UUID.self),
                                    appID: try row.decode(column: "app_id", as: UInt16.self))
        let lastUsed = try row.decode(column: "last_used_at", as: Date?.self)
        if lastUsed.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            try await sql.raw("UPDATE device_token SET last_used_at = \(bind: now) WHERE id = \(bind: session.tokenID)")
                .run()
            try await sql.raw("UPDATE device SET last_seen_at = \(bind: now) WHERE id = \(bind: session.deviceID)")
                .run()
        }
        request.auth.login(session)
    }

    /// Whether a token is still usable: unexpired, unrevoked, its device and key unrevoked, its app enabled. For
    /// long-lived connections (the stream re-checks every 5 minutes).
    static func isValid(tokenID: UUID, on sql: any SQLDatabase, now: Date) async throws -> Bool {
        let row = try await sql.raw("""
            SELECT 1 AS ok FROM device_token t
            JOIN device d ON d.id = t.device_id
            JOIN app a ON a.id = d.app_id
            LEFT JOIN attested_key k ON k.id = d.attested_key_id
            WHERE t.id = \(bind: tokenID) AND t.expires_at > \(bind: now) AND t.revoked_at IS NULL
              AND d.revoked_at IS NULL AND k.revoked_at IS NULL AND a.enabled = 1
            """).all().first
        return row != nil
    }
}
