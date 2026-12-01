import Crypto
import Fluent
import Foundation
import SQLKit

/// Device ids, bearer tokens and challenges (plan §7.2).
enum DeviceCredentials {
    static let tokenLifetime: TimeInterval = 30 * 86_400
    static let challengeLifetime: TimeInterval = 300
    /// After a renewal the previous tokens stay valid this long, so an interrupted exchange cannot lock a device out.
    static let overlap: TimeInterval = 86_400

    /// The device id derived from the key: the first 16 bytes of `SHA256("blinkhub-device-v1" ‖ keyId)`.
    static func deviceID(keyID: Data) -> UUID {
        let d = Array(SHA256.hash(data: Data("blinkhub-device-v1".utf8) + keyID))
        return UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8], d[9], d[10], d[11], d[12], d[13],
                           d[14], d[15]))
    }

    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: 0 ... 255, using: &generator) })
    }

    /// 32 random bytes as unpadded base64url: 43 characters.
    static func newToken() -> String {
        randomBytes(32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func hash(token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    /// Stores the hash of a new token for the device and returns the token (shown once) and its id.
    static func issueToken(deviceID: UUID, on db: any Database, now: Date) async throws
        -> (token: String, id: UUID, expiresAt: Date) {
        let token = newToken()
        let row = DeviceTokenModel()
        row.id = UUID()
        row.deviceID = deviceID
        row.tokenSHA256 = Binary(hash(token: token))
        row.issuedAt = now
        row.expiresAt = now + tokenLifetime
        try await row.create(on: db)
        return (token, row.id!, row.expiresAt)
    }

    /// A new one-time challenge.
    static func createChallenge(purpose: String, lifetime: TimeInterval, on db: any Database, now: Date) async throws
        -> AttestChallengeModel {
        let c = AttestChallengeModel()
        c.id = UUID()
        c.challenge = Binary(randomBytes(32))
        c.purpose = purpose
        c.createdAt = now
        c.expiresAt = now + lifetime
        try await c.create(on: db)
        return c
    }

    /// Spends a challenge: it must exist with that purpose, be unexpired and unused. Locked with `FOR UPDATE` so that
    /// two requests cannot both spend it. Returns the challenge bytes, or nil when it cannot be used.
    static func consumeChallenge(id: UUID? = nil, value: Data? = nil, purpose: String, on db: any Database, now: Date)
        async throws -> Data? {
        try await db.transaction { tx in
            let sql = tx as! any SQLDatabase
            let condition: SQLQueryString = id.map { "id = \(bind: $0)" } ?? "challenge = \(bind: Binary(value ?? Data()))"
            guard let row = try await sql.raw("""
                SELECT id, challenge, purpose, expires_at, used_at FROM attest_challenge WHERE \(condition) FOR UPDATE
                """).all().first
            else { return nil }
            let found = try row.decode(column: "id", as: UUID.self)
            let usedAt = try row.decode(column: "used_at", as: Date?.self)
            let expires = try row.decode(column: "expires_at", as: Date.self)
            let kind = try row.decode(column: "purpose", as: String.self)
            guard usedAt == nil, expires > now, kind == purpose else { return nil }
            try await sql.raw("UPDATE attest_challenge SET used_at = \(bind: now) WHERE id = \(bind: found)").run()
            return try row.decode(column: "challenge", as: Binary.self).data
        }
    }
}
