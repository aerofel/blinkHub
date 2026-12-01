import BlinkHubCore
import Crypto
import X509
import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

extension DatabaseTests {
    @Suite struct AttestFlowTests {
        let fixture: AppAttestFixture
        let clock = TestClock()

        init() throws {
            fixture = try AppAttestFixture()
        }

        func dependencies(roots: [Certificate]?? = .none) -> Dependencies {
            var d = Dependencies()
            d.now = clock.function
            d.attestRoots = roots ?? [fixture.root.certificate]
            return d
        }

        static func addApps(_ app: Application) async throws {
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                       allowDevelopment: false, on: app.db, now: Date())
            _ = try await AppAdmin.add(slug: "bravo", teamID: AppAttestFixture.teamB, bundleID: AppAttestFixture.bundleB,
                                       allowDevelopment: false, on: app.db, now: Date())
        }

        // MARK: Requests

        static func post<Body: Content>(_ app: Application, _ path: String, _ body: Body) async throws
            -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.testing().test(.POST, path, beforeRequest: { req in
                try req.content.encode(body)
            }, afterResponse: { response = $0 })
            return try #require(response)
        }

        static func get(_ app: Application, _ path: String, token: String) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.testing().test(.GET, path, headers: ["Authorization": "Bearer \(token)"]) { response = $0 }
            return try #require(response)
        }

        static func decode<T: Decodable>(_ type: T.Type, _ res: TestingHTTPResponse) throws -> T {
            try WireJSON.decoder().decode(T.self, from: Data(buffer: res.body))
        }

        static func errorCode(_ res: TestingHTTPResponse) -> String? {
            try? decode(ErrorBody.self, res).error.code
        }

        func challenge(_ app: Application, purpose: String = "attest") async throws -> ChallengeResponse {
            let res = try await Self.post(app, "v1/attest/challenge", ChallengeRequest(purpose: purpose))
            #expect(res.status == .ok)
            return try Self.decode(ChallengeResponse.self, res)
        }

        func register(_ app: Application, _ c: ChallengeResponse, options: AppAttestFixture.Options = .init())
            async throws -> TestingHTTPResponse {
            let bytes = try #require(Data(base64Encoded: c.challenge))
            let attestation = try fixture.attestation(clientDataHash: Data(SHA256.hash(data: bytes)), options)
            return try await Self.post(app, "v1/attest/register", RegisterRequest(
                challengeID: c.challengeID, keyId: fixture.keyID.base64EncodedString(),
                attestation: attestation.base64EncodedString(), platform: "ios", appVersion: "1.0"))
        }

        func renew(_ app: Application, challenge: String, deviceID: String, counter: UInt32) async throws
            -> TestingHTTPResponse {
            let clientData = try JSONEncoder().encode(AssertionClientData(challenge: challenge, deviceID: deviceID))
            let assertion = try fixture.assertion(clientDataHash: Data(SHA256.hash(data: clientData)), counter: counter)
            return try await Self.post(app, "v1/auth/token", TokenRequest(
                keyId: fixture.keyID.base64EncodedString(), clientData: clientData.base64EncodedString(),
                assertion: assertion.base64EncodedString()))
        }

        // MARK: Tests

        @Test func `Register, use the token, then renew it with an assertion`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let registered = try await register(app, try await challenge(app))
                #expect(registered.status == .ok)
                let first = try Self.decode(TokenResponse.self, registered)
                #expect(first.deviceID == DeviceCredentials.deviceID(keyID: fixture.keyID).uuidString)
                #expect(first.token.count == 43)
                #expect(first.expiresAt == clock.now + DeviceCredentials.tokenLifetime)
                #expect(try await Self.get(app, "v1/sigmets", token: first.token).status == .ok)

                // Renewal with the challenge handed out at registration: one round trip.
                let renewed = try await renew(app, challenge: first.refreshChallenge.challenge,
                                              deviceID: first.deviceID, counter: 1)
                #expect(renewed.status == .ok)
                let second = try Self.decode(TokenResponse.self, renewed)
                #expect(second.deviceID == first.deviceID)
                #expect(second.token != first.token)
                #expect(try await Self.get(app, "v1/sigmets", token: second.token).status == .ok)
                // The previous token still works, for a day at most.
                #expect(try await Self.get(app, "v1/sigmets", token: first.token).status == .ok)
                clock.advance(DeviceCredentials.overlap + 1)
                #expect(try await Self.get(app, "v1/sigmets", token: first.token).status == .unauthorized)
                #expect(try await Self.get(app, "v1/sigmets", token: second.token).status == .ok)

                // The same assertion again: its challenge is spent. A new challenge with the old counter: replay.
                let again = try await renew(app, challenge: first.refreshChallenge.challenge, deviceID: first.deviceID,
                                            counter: 1)
                #expect(again.status == .unauthorized)
                #expect(Self.errorCode(again) == "challenge_invalid")
                let fresh = try await challenge(app, purpose: "assert")
                let replay = try await renew(app, challenge: fresh.challenge, deviceID: first.deviceID, counter: 1)
                #expect(replay.status == .unauthorized)
                #expect(Self.errorCode(replay) == "assertion_refused")
            }
        }

        @Test func `A challenge is spent even when verification fails, and cannot be reused`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let c = try await challenge(app)
                var unknown = AppAttestFixture.Options()
                unknown.appID = "ZZZZZ99999.aero.blink.unknown"
                let refused = try await register(app, c, options: unknown)
                #expect(refused.status == .unauthorized)
                #expect(Self.errorCode(refused) == "attestation_refused")
                let reused = try await register(app, c)
                #expect(reused.status == .unauthorized)
                #expect(Self.errorCode(reused) == "challenge_invalid")
                // An expired challenge is refused too.
                let late = try await challenge(app)
                clock.advance(DeviceCredentials.challengeLifetime + 1)
                #expect(Self.errorCode(try await register(app, late)) == "challenge_invalid")
            }
        }

        @Test func `Registering the same key twice returns the same device`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let a = try Self.decode(TokenResponse.self, try await register(app, try await challenge(app)))
                let b = try Self.decode(TokenResponse.self, try await register(app, try await challenge(app)))
                #expect(a.deviceID == b.deviceID)
                #expect(a.token != b.token)
                #expect(try await DeviceModel.query(on: app.db).count() == 1)
                #expect(try await AttestedKeyModel.query(on: app.db).count() == 1)
            }
        }

        @Test func `Two concurrent renewals give one success and one retry`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let first = try Self.decode(TokenResponse.self, try await register(app, try await challenge(app)))
                let c1 = try await challenge(app, purpose: "assert")
                let c2 = try await challenge(app, purpose: "assert")
                // Two assertions with the same counter, as when two requests race on one device.
                async let r1 = renew(app, challenge: c1.challenge, deviceID: first.deviceID, counter: 5)
                async let r2 = renew(app, challenge: c2.challenge, deviceID: first.deviceID, counter: 5)
                let statuses = [try await r1.status.code, try await r2.status.code].sorted()
                #expect(statuses == [200, 409])
            }
        }

        @Test func `A revoked device or a disabled app answers 401 in the contract's shape`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let first = try Self.decode(TokenResponse.self, try await register(app, try await challenge(app)))
                let admin = try await DeviceAdmin.create(appSlug: "bravo", label: "curl", platform: nil, on: app.db,
                                                         now: clock.now)
                try await DeviceRevocation.revoke(try #require(UUID(uuidString: first.deviceID)), on: app.db,
                                                  now: clock.now)
                let res = try await Self.get(app, "v1/sigmets", token: first.token)
                #expect(res.status == .unauthorized)
                #expect(Self.errorCode(res) == "unauthorized")
                // A revoked device cannot renew either.
                let renewal = try await renew(app, challenge: first.refreshChallenge.challenge,
                                              deviceID: first.deviceID, counter: 1)
                #expect(renewal.status == .unauthorized)

                #expect(try await Self.get(app, "v1/sigmets", token: admin.token).status == .ok)
                let bravo = try #require(try await AppModel.query(on: app.db).filter(\.$slug == "bravo").first())
                bravo.enabled = false
                try await bravo.save(on: app.db)
                #expect(try await Self.get(app, "v1/sigmets", token: admin.token).status == .unauthorized)
            }
        }

        @Test func `Without the root certificate registration answers try later and tokens still work`()
            async throws {
            try await withTestApp(dependencies: dependencies(roots: .some(nil))) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let admin = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                         now: clock.now)
                let res = try await register(app, try await challenge(app))
                #expect(res.status == .serviceUnavailable)
                #expect(Self.errorCode(res) == "try_later")
                #expect(try await Self.get(app, "v1/sigmets", token: admin.token).status == .ok)
            }
        }

        @Test func `The 61st request in a minute answers 429`() async throws {
            try await withTestApp(dependencies: dependencies()) { app in
                try await TestDatabase.reset(app)
                try await Self.addApps(app)
                let admin = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                         now: clock.now)
                for _ in 0 ..< 60 {
                    #expect(try await Self.get(app, "v1/sigmets", token: admin.token).status == .ok)
                }
                let limited = try await Self.get(app, "v1/sigmets", token: admin.token)
                #expect(limited.status == .tooManyRequests)
                #expect(limited.headers.first(name: "Retry-After").flatMap(Int.init).map { $0 > 0 } == true)
                #expect(Self.errorCode(limited) == "rate_limited")
                clock.advance(60)
                #expect(try await Self.get(app, "v1/sigmets", token: admin.token).status == .ok)
            }
        }
    }
}
