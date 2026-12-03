import Fluent
import Foundation
import SQLKit
import Vapor

/// What a service token may do on the operator API.
enum OpsScope: String, CaseIterable, Sendable {
    /// The read endpoints.
    case read
    /// The named watches (read and write).
    case watch
}

/// The authenticated consumer of an operator API request.
struct ServiceSession: Authenticatable, Sendable {
    var tokenID: UUID
    /// The consumer's name; operator watches belong to it.
    var name: String
    var scopes: Set<OpsScope>
}

/// `Authorization: Bearer <service token>` on `/ops/v1`: the SHA-256 is looked up in `service_token`; the token must be
/// unrevoked and unexpired. Device tokens are not accepted here, and service tokens are not accepted on `/v1`
/// (`BearerAuthenticator` reads `device_token` only). `last_used_at` is written at most once a minute.
struct ServiceTokenAuthenticator: AsyncBearerAuthenticator {
    func authenticate(bearer: BearerAuthorization, for request: Request) async throws {
        let now = request.hub.now()
        let sql = request.db as! any SQLDatabase
        guard bearer.token.count <= 128, let row = try await sql.raw("""
            SELECT id, name, scopes, expires_at, revoked_at, last_used_at FROM service_token
            WHERE token_sha256 = \(bind: Binary(DeviceCredentials.hash(token: bearer.token)))
            """).all().first
        else { return }
        guard try row.decode(column: "revoked_at", as: Date?.self) == nil,
              try row.decode(column: "expires_at", as: Date?.self).map({ $0 > now }) ?? true
        else { return }
        let id = try row.decode(column: "id", as: UUID.self)
        let scopes = Set(try row.decode(column: "scopes", as: String.self).split(separator: ",")
            .compactMap { OpsScope(rawValue: String($0)) })
        if try row.decode(column: "last_used_at", as: Date?.self).map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            try await sql.raw("UPDATE service_token SET last_used_at = \(bind: now) WHERE id = \(bind: id)").run()
        }
        request.auth.login(ServiceSession(tokenID: id, name: try row.decode(column: "name", as: String.self),
                                          scopes: scopes))
    }
}

/// `blinkhub ops-token create | list | revoke`.
enum ServiceTokenAdmin {
    struct Listed: Sendable, Equatable {
        var id: UUID
        var name: String
        var scopes: String
        var note: String?
        var createdAt: Date
        var expiresAt: Date?
        var lastUsedAt: Date?
        var revokedAt: Date?

        func state(at now: Date) -> String {
            if revokedAt != nil { return "revoked" }
            if let expiresAt, expiresAt <= now { return "expired" }
            return "active"
        }
    }

    /// A consumer name: 1 to 64 letters, digits, `-` or `_`.
    static func isValidName(_ name: String) -> Bool {
        (1 ... 64).contains(name.utf8.count) && name.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F
        }
    }

    /// Parses `read`, `watch` or `read,watch` into the stored text (fixed order).
    static func parseScopes(_ text: String?) throws -> String {
        let parts = (text ?? "read").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty, parts.allSatisfy({ OpsScope(rawValue: $0) != nil }) else {
            throw CommandFailure(description: "--scopes: read, watch or read,watch")
        }
        return OpsScope.allCases.map(\.rawValue).filter(parts.contains).joined(separator: ",")
    }

    /// Stores the hash of a new token and returns the token (shown once).
    static func create(name: String?, scopes: String?, expiresInDays: Int?, note: String?, on db: any Database,
                       now: Date) async throws -> (id: UUID, token: String, scopes: String, expiresAt: Date?) {
        guard let name, isValidName(name) else {
            throw CommandFailure(description: "--name: 1 to 64 letters, digits, '-' or '_'")
        }
        let scopeText = try parseScopes(scopes)
        if let days = expiresInDays, !(1 ... 3650).contains(days) {
            throw CommandFailure(description: "--expires-days: 1 to 3650")
        }
        let expiresAt = expiresInDays.map { now + TimeInterval($0) * 86_400 }
        let token = DeviceCredentials.newToken()
        let id = UUID()
        let sql = db as! any SQLDatabase
        try await sql.raw("""
            INSERT INTO service_token (id, name, token_sha256, scopes, note, created_at, expires_at)
            VALUES (\(bind: id), \(bind: name), \(bind: Binary(DeviceCredentials.hash(token: token))), \(bind: scopeText),
                    \(bind: note.map { String($0.prefix(200)) }), \(bind: now), \(bind: expiresAt))
            """).run()
        return (id, token, scopeText, expiresAt)
    }

    static func list(on db: any Database) async throws -> [Listed] {
        let sql = db as! any SQLDatabase
        return try await sql.raw("""
            SELECT id, name, scopes, note, created_at, expires_at, last_used_at, revoked_at FROM service_token
            ORDER BY name, created_at
            """).all().map { r in
            Listed(id: try r.decode(column: "id", as: UUID.self), name: try r.decode(column: "name", as: String.self),
                   scopes: try r.decode(column: "scopes", as: String.self),
                   note: try r.decode(column: "note", as: String?.self),
                   createdAt: try r.decode(column: "created_at", as: Date.self),
                   expiresAt: try r.decode(column: "expires_at", as: Date?.self),
                   lastUsedAt: try r.decode(column: "last_used_at", as: Date?.self),
                   revokedAt: try r.decode(column: "revoked_at", as: Date?.self))
        }
    }

    /// Revokes one token by id. Its consumer's watches stay (they belong to the name).
    static func revoke(_ id: UUID, on db: any Database, now: Date) async throws {
        let sql = db as! any SQLDatabase
        guard try await sql.raw("SELECT 1 AS x FROM service_token WHERE id = \(bind: id)").all().first != nil else {
            throw CommandFailure(description: "no service token \(id.uuidString)")
        }
        try await sql.raw("""
            UPDATE service_token SET revoked_at = \(bind: now) WHERE id = \(bind: id) AND revoked_at IS NULL
            """).run()
    }
}
