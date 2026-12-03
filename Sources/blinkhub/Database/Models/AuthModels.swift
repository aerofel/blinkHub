import Fluent
import Foundation

/// `app`: one row per accepted (Team ID, bundle ID) pair (plan §7.3 step 5).
final class AppModel: Model, @unchecked Sendable {
    static let schema = "app"

    // Int: the MySQL driver reads the last insert id only into Int-like types (SMALLINT UNSIGNED column).
    @ID(custom: "id", generatedBy: .database) var id: Int?
    @Field(key: "slug") var slug: String
    @Field(key: "team_id") var teamID: String
    @Field(key: "bundle_id") var bundleID: String
    /// SHA-256 of `<team_id>.<bundle_id>`: the RP ID hash of the app's attestations.
    @Field(key: "app_id_sha256") var appIDSHA256: Binary
    @Field(key: "allow_development") var allowDevelopment: Bool
    @OptionalField(key: "apns_key_id") var apnsKeyID: UInt16?
    @OptionalField(key: "apns_topic") var apnsTopic: String?
    @Field(key: "enabled") var enabled: Bool
    @Field(key: "created_at") var createdAt: Date

    init() {}
}

/// `attested_key`: a Secure Enclave key that passed attestation.
final class AttestedKeyModel: Model, @unchecked Sendable {
    static let schema = "attested_key"

    @ID(custom: "id", generatedBy: .user) var id: UUID?
    @Field(key: "app_id") var appID: UInt16
    @Field(key: "key_id") var keyID: Binary
    @Field(key: "public_key") var publicKey: Binary
    @Field(key: "environment") var environment: String
    @Field(key: "counter") var counter: UInt32
    @OptionalField(key: "receipt") var receipt: Binary?
    @Field(key: "created_at") var createdAt: Date
    @OptionalField(key: "last_assert_at") var lastAssertAt: Date?
    @OptionalField(key: "revoked_at") var revokedAt: Date?

    init() {}
}

/// `device`: one install of one app. No personal data.
final class DeviceModel: Model, @unchecked Sendable {
    static let schema = "device"

    @ID(custom: "id", generatedBy: .user) var id: UUID?
    @Field(key: "app_id") var appID: UInt16
    @OptionalField(key: "attested_key_id") var attestedKeyID: UUID?
    @Field(key: "platform") var platform: String
    @OptionalField(key: "app_version") var appVersion: String?
    @OptionalField(key: "apns_token") var apnsToken: String?
    @OptionalField(key: "apns_environment") var apnsEnvironment: String?
    @OptionalField(key: "apns_token_at") var apnsTokenAt: Date?
    @OptionalField(key: "live_activity_token") var liveActivityToken: String?
    @OptionalField(key: "label") var label: String?
    @Field(key: "created_at") var createdAt: Date
    @Field(key: "updated_at") var updatedAt: Date
    @OptionalField(key: "last_seen_at") var lastSeenAt: Date?
    @OptionalField(key: "apns_invalid_at") var apnsInvalidAt: Date?
    @OptionalField(key: "revoked_at") var revokedAt: Date?

    init() {}
}

/// `device_token`: a bearer token of a device. Only the SHA-256 of the token is stored.
final class DeviceTokenModel: Model, @unchecked Sendable {
    static let schema = "device_token"

    @ID(custom: "id", generatedBy: .user) var id: UUID?
    @Field(key: "device_id") var deviceID: UUID
    @Field(key: "token_sha256") var tokenSHA256: Binary
    @Field(key: "issued_at") var issuedAt: Date
    @Field(key: "expires_at") var expiresAt: Date
    @OptionalField(key: "last_used_at") var lastUsedAt: Date?
    @OptionalField(key: "revoked_at") var revokedAt: Date?

    init() {}
}

/// `attest_challenge`: a one-time challenge for an attestation or an assertion.
final class AttestChallengeModel: Model, @unchecked Sendable {
    static let schema = "attest_challenge"

    @ID(custom: "id", generatedBy: .user) var id: UUID?
    @Field(key: "challenge") var challenge: Binary
    @Field(key: "purpose") var purpose: String
    @Field(key: "created_at") var createdAt: Date
    @Field(key: "expires_at") var expiresAt: Date
    @OptionalField(key: "used_at") var usedAt: Date?

    init() {}
}
