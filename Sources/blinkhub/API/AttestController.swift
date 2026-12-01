import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit
import Vapor

/// Device registration with App Attest and token renewal with an assertion (plan §7.2). Unauthenticated, limited
/// per client address.
struct AttestController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.post("attest", "challenge", use: challenge)
        routes.post("attest", "register", use: register)
        routes.post("auth", "token", use: token)
    }

    // MARK: - POST /v1/attest/challenge

    func challenge(req: Request) async throws -> ChallengeResponse {
        try await req.limitByAddress()
        let body = (try? req.content.decode(ChallengeRequest.self)) ?? ChallengeRequest()
        let purpose = body.purpose ?? "attest"
        guard ["attest", "assert"].contains(purpose) else { throw APIError.badRequest("purpose is attest or assert") }
        let c = try await DeviceCredentials.createChallenge(purpose: purpose, lifetime: DeviceCredentials.challengeLifetime,
                                                            on: req.db, now: req.hub.now())
        return ChallengeResponse(challengeID: c.id!.uuidString, challenge: c.challenge.data.base64EncodedString(),
                                 expiresIn: Int(DeviceCredentials.challengeLifetime))
    }

    // MARK: - POST /v1/attest/register

    func register(req: Request) async throws -> TokenResponse {
        try await req.limitByAddress()
        let body = try req.content.decode(RegisterRequest.self)
        guard let challengeID = UUID(uuidString: body.challengeID),
              let keyID = Data(base64Encoded: body.keyId), keyID.count == 32,
              let attestation = Data(base64Encoded: body.attestation),
              ["ios", "macos"].contains(body.platform)
        else { throw APIError.badRequest("malformed registration") }
        let appVersion = body.appVersion.map { String($0.prefix(32)) }
        guard let verifier = req.hub.attestVerifier else {
            throw APIError.tryLater("registration is unavailable; try later")
        }
        let now = req.hub.now()

        // The challenge is spent before anything else, so it is gone even when verification fails (§7.3 step 9).
        guard let challenge = try await DeviceCredentials.consumeChallenge(id: challengeID, purpose: "attest",
                                                                           on: req.db, now: now)
        else { throw APIError.unauthorized("challenge unknown, used or expired", code: "challenge_invalid") }

        let apps = try await AppModel.query(on: req.db).filter(\.$enabled == true).all().map {
            AttestApp(id: UInt16($0.id!), appIDHash: $0.appIDSHA256.data, allowDevelopment: $0.allowDevelopment)
        }
        let attested: AppAttestVerifier.Attested
        do {
            attested = try await verifier.verifyAttestation(object: attestation, keyID: keyID,
                                                            clientDataHash: Data(SHA256.hash(data: challenge)),
                                                            apps: apps)
        } catch {
            req.logger.info("attestation refused: \(error)")
            throw APIError.unauthorized("attestation refused", code: "attestation_refused")
        }

        let deviceID = DeviceCredentials.deviceID(keyID: keyID)
        try await req.db.transaction { db in
            if let key = try await AttestedKeyModel.query(on: db)
                .filter(\.$appID == attested.appID).filter(\.$keyID == Binary(keyID)).first() {
                // The same key again (a lost answer): the same device, with a fresh token.
                let device = try await DeviceModel.query(on: db).filter(\.$attestedKeyID == key.id!).first()
                guard key.revokedAt == nil, let device, device.revokedAt == nil else {
                    throw APIError.unauthorized("device revoked", code: "revoked")
                }
                device.appVersion = appVersion ?? device.appVersion
                device.updatedAt = now
                try await device.save(on: db)
                return
            }
            let key = AttestedKeyModel()
            key.id = UUID()
            key.appID = attested.appID
            key.keyID = Binary(keyID)
            key.publicKey = Binary(attested.publicKey)
            key.environment = attested.environment
            key.counter = 0
            key.receipt = attested.receipt.map(Binary.init)
            key.createdAt = now
            try await key.create(on: db)

            let device = DeviceModel()
            device.id = deviceID
            device.appID = attested.appID
            device.attestedKeyID = key.id
            device.platform = body.platform
            device.appVersion = appVersion
            device.createdAt = now
            device.updatedAt = now
            try await device.create(on: db)
        }
        return try await tokenResponse(deviceID: deviceID, req: req, now: now)
    }

    // MARK: - POST /v1/auth/token

    func token(req: Request) async throws -> TokenResponse {
        try await req.limitByAddress()
        let body = try req.content.decode(TokenRequest.self)
        guard let keyID = Data(base64Encoded: body.keyId), keyID.count == 32,
              let clientData = Data(base64Encoded: body.clientData),
              let assertion = Data(base64Encoded: body.assertion),
              let signed = try? JSONDecoder().decode(AssertionClientData.self, from: clientData),
              let challenge = Data(base64Encoded: signed.challenge),
              let claimedDevice = UUID(uuidString: signed.deviceID)
        else { throw APIError.badRequest("malformed token request") }
        let now = req.hub.now()
        let refused = APIError.unauthorized("assertion refused", code: "assertion_refused")

        let deviceID = DeviceCredentials.deviceID(keyID: keyID)
        guard claimedDevice == deviceID,
              let device = try await DeviceModel.find(deviceID, on: req.db), device.revokedAt == nil,
              let keyRowID = device.attestedKeyID,
              let key = try await AttestedKeyModel.find(keyRowID, on: req.db), key.revokedAt == nil,
              key.keyID.data == keyID,
              let app = try await AppModel.find(Int(key.appID), on: req.db), app.enabled
        else { throw refused }

        guard try await DeviceCredentials.consumeChallenge(value: challenge, purpose: "assert", on: req.db, now: now)
            != nil
        else { throw APIError.unauthorized("challenge unknown, used or expired", code: "challenge_invalid") }

        guard let verifier = req.hub.attestVerifier ?? fallbackVerifier(req) else { throw refused }
        let counter: UInt32
        do {
            counter = try verifier.verifyAssertion(assertion, clientDataHash: Data(SHA256.hash(data: clientData)),
                                                   publicKey: key.publicKey.data, appIDHash: app.appIDSHA256.data,
                                                   lastCounter: key.counter)
        } catch {
            req.logger.info("assertion refused: \(error)")
            throw refused
        }

        // Replay protection: the stored counter only moves up; losing a race means "retry with a new challenge".
        let stored = try await req.db.transaction { db -> Bool in
            let sql = db as! any SQLDatabase
            guard let row = try await sql.raw("SELECT counter FROM attested_key WHERE id = \(bind: keyRowID) FOR UPDATE")
                .all().first,
                try row.decode(column: "counter", as: UInt32.self) < counter
            else { return false }
            try await sql.raw("""
                UPDATE attested_key SET counter = \(bind: counter), last_assert_at = \(bind: now)
                WHERE id = \(bind: keyRowID)
                """).run()
            // Earlier tokens stay valid for a day at most.
            try await sql.raw("""
                UPDATE device_token SET expires_at = LEAST(expires_at, \(bind: now + DeviceCredentials.overlap))
                WHERE device_id = \(bind: deviceID) AND revoked_at IS NULL AND expires_at > \(bind: now)
                """).run()
            return true
        }
        guard stored else {
            throw APIError(status: .conflict, code: "retry", message: "assertion counter out of order; retry")
        }
        return try await tokenResponse(deviceID: deviceID, req: req, now: now)
    }

    /// Assertions need no certificate chain, so token renewal keeps working when the root could not be loaded.
    private func fallbackVerifier(_ req: Request) -> AppAttestVerifier? {
        AppAttestVerifier(roots: [], allowDevelopment: req.hub.config.attestAllowDevelopment,
                          now: req.hub.now)
    }

    private func tokenResponse(deviceID: UUID, req: Request, now: Date) async throws -> TokenResponse {
        let issued = try await DeviceCredentials.issueToken(deviceID: deviceID, on: req.db, now: now)
        let refresh = try await DeviceCredentials.createChallenge(purpose: "assert",
                                                                  lifetime: issued.expiresAt.timeIntervalSince(now),
                                                                  on: req.db, now: now)
        return TokenResponse(
            deviceID: deviceID.uuidString, token: issued.token, expiresAt: issued.expiresAt,
            refreshChallenge: .init(challengeID: refresh.id!.uuidString,
                                    challenge: refresh.challenge.data.base64EncodedString(),
                                    expiresAt: refresh.expiresAt))
    }
}
