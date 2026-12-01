import Foundation

// Wire objects of device registration and token renewal (plan §7.2). Binary values are standard base64.

/// `POST /v1/attest/challenge` body. `purpose` is `attest` (default) or `assert`.
public struct ChallengeRequest: Codable, Sendable, Equatable {
    public var purpose: String?

    public init(purpose: String? = nil) { self.purpose = purpose }
}

/// A one-time challenge: 32 random bytes.
public struct ChallengeResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var challengeID: String
    public var challenge: String
    public var expiresIn: Int

    public init(challengeID: String, challenge: String, expiresIn: Int) {
        self.schemaVersion = 1
        self.challengeID = challengeID
        self.challenge = challenge
        self.expiresIn = expiresIn
    }
}

/// `POST /v1/attest/register` body.
public struct RegisterRequest: Codable, Sendable, Equatable {
    public var challengeID: String
    public var keyId: String
    public var attestation: String
    public var platform: String
    public var appVersion: String?

    public init(challengeID: String, keyId: String, attestation: String, platform: String, appVersion: String?) {
        self.challengeID = challengeID
        self.keyId = keyId
        self.attestation = attestation
        self.platform = platform
        self.appVersion = appVersion
    }
}

/// `POST /v1/auth/token` body. `clientData` is the base64 of the JSON `{ "challenge": …, "deviceID": … }` that the
/// assertion signs.
public struct TokenRequest: Codable, Sendable, Equatable {
    public var keyId: String
    public var clientData: String
    public var assertion: String

    public init(keyId: String, clientData: String, assertion: String) {
        self.keyId = keyId
        self.clientData = clientData
        self.assertion = assertion
    }
}

/// What the app signs to renew its token.
public struct AssertionClientData: Codable, Sendable, Equatable {
    public var challenge: String
    public var deviceID: String

    public init(challenge: String, deviceID: String) {
        self.challenge = challenge
        self.deviceID = deviceID
    }
}

/// The answer of a registration or a renewal: the bearer token (shown once) and the challenge for the next renewal,
/// valid for the token's lifetime so that a renewal over a slow link takes a single round trip.
public struct TokenResponse: Codable, Sendable, Equatable {
    public struct RefreshChallenge: Codable, Sendable, Equatable {
        public var challengeID: String
        public var challenge: String
        public var expiresAt: Date

        public init(challengeID: String, challenge: String, expiresAt: Date) {
            self.challengeID = challengeID
            self.challenge = challenge
            self.expiresAt = expiresAt
        }
    }

    public var schemaVersion: Int
    public var deviceID: String
    public var token: String
    public var expiresAt: Date
    public var refreshChallenge: RefreshChallenge

    public init(deviceID: String, token: String, expiresAt: Date, refreshChallenge: RefreshChallenge) {
        self.schemaVersion = 1
        self.deviceID = deviceID
        self.token = token
        self.expiresAt = expiresAt
        self.refreshChallenge = refreshChallenge
    }
}
