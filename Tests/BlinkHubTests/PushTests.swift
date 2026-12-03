import BlinkHubCore
import Crypto
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// An APNs endpoint that records requests and answers from a script (200 when the script is empty).
final class FakeAPNs: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [OutboundRequest] = []
    private var script: [(Int, String)] = []

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var requests: [OutboundRequest] { locked { _requests } }

    func answer(_ status: Int, _ body: String = "") { locked { script.append((status, body)) } }

    func send(_ request: OutboundRequest) async throws -> OutboundResponse {
        let (status, body) = locked {
            _requests.append(request)
            return script.isEmpty ? (200, "") : script.removeFirst()
        }
        return OutboundResponse(status: status, headers: [("apns-id", UUID().uuidString)], body: Data(body.utf8))
    }
}

extension OutboundRequest {
    func header(_ name: String) -> String? { headers.first { $0.0 == name }?.1 }

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any]) ?? [:]
    }

    /// The decoded JWT parts of the `authorization` header.
    var jwt: (header: [String: Any], claims: [String: Any])? {
        guard let auth = header("authorization"), auth.hasPrefix("bearer ") else { return nil }
        let parts = auth.dropFirst(7).split(separator: ".").map(String.init)
        guard parts.count == 3 else { return nil }
        func decode(_ s: String) -> [String: Any] {
            var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            return (Data(base64Encoded: b).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        }
        return (decode(parts[0]), decode(parts[1]))
    }
}

struct APNsClientTests {
    static let key = APNsKey(rowID: 1, teamID: "AAAAA11111", keyID: "KEYAAAAAA1", signer: P256.Signing.PrivateKey())
    static let t0 = Date(timeIntervalSince1970: 1_796_109_300)

    static func notification(_ type: APNsNotification.PushType) -> APNsNotification {
        APNsNotification(deviceToken: String(repeating: "ab", count: 32), topic: "com.example.app", pushType: type,
                         payload: Data("{}".utf8), expiration: t0 + 3600, collapseID: type == .alert ? "NWWW A0001/26" : nil)
    }

    @Test func `The provider token is an ES256 JWT that verifies, reused for 45 minutes`() async throws {
        let tokens = APNsTokens()
        let token = try await tokens.token(for: Self.key, now: Self.t0)
        let parts = token.split(separator: ".").map(String.init)
        try #require(parts.count == 3)
        #expect(Data(base64URL: parts[0]).map { String(decoding: $0, as: UTF8.self) } == #"{"alg":"ES256","kid":"KEYAAAAAA1"}"#)
        #expect(Data(base64URL: parts[1]).map { String(decoding: $0, as: UTF8.self) } == #"{"iss":"AAAAA11111","iat":1796109300}"#)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: try #require(Data(base64URL: parts[2])))
        #expect(Self.key.signer.publicKey.isValidSignature(signature, for: Data("\(parts[0]).\(parts[1])".utf8)))
        #expect(try await tokens.token(for: Self.key, now: Self.t0 + 44 * 60) == token)
        #expect(try await tokens.token(for: Self.key, now: Self.t0 + 45 * 60) != token)
    }

    @Test func `Requests carry topic, push type, priority, expiration and collapse id; the host follows the environment`()
        throws {
        let client = APNsClient(transport: FakeAPNs(), tokens: APNsTokens(), now: { Self.t0 })
        let alert = client.request(Self.notification(.alert), token: "T", environment: .production)
        #expect(alert.url == "https://api.push.apple.com/3/device/\(String(repeating: "ab", count: 32))")
        #expect(alert.method == .POST)
        #expect(alert.header("apns-push-type") == "alert" && alert.header("apns-priority") == "10")
        #expect(alert.header("apns-topic") == "com.example.app")
        #expect(alert.header("apns-collapse-id") == "NWWW A0001/26")
        #expect(alert.header("apns-expiration") == "1796112900")
        #expect(alert.header("authorization") == "bearer T")
        let background = client.request(Self.notification(.background), token: "T", environment: .sandbox)
        #expect(background.url.hasPrefix("https://api.sandbox.push.apple.com/3/device/"))
        #expect(background.header("apns-push-type") == "background" && background.header("apns-priority") == "5")
        #expect(background.header("apns-collapse-id") == nil)
    }

    static let outcomes: [(Int, String, APNsOutcome)] = [
        (200, "", .sent),
        (410, #"{"reason":"Unregistered","timestamp":1796109300000}"#,
         .invalidToken(reason: "Unregistered", since: Date(timeIntervalSince1970: 1_796_109_300))),
        (400, #"{"reason":"BadDeviceToken"}"#, .invalidToken(reason: "BadDeviceToken", since: nil)),
        (400, #"{"reason":"DeviceTokenNotForTopic"}"#, .invalidToken(reason: "DeviceTokenNotForTopic", since: nil)),
        (400, #"{"reason":"PayloadTooLarge"}"#, .dropped(reason: "PayloadTooLarge")),
        (403, #"{"reason":"InvalidProviderToken"}"#, .keyRefused(reason: "InvalidProviderToken")),
        (429, #"{"reason":"TooManyRequests"}"#, .deviceThrottled),
        (429, #"{"reason":"TooManyProviderTokenUpdates"}"#, .retryLater(reason: "TooManyProviderTokenUpdates")),
        (500, #"{"reason":"InternalServerError"}"#, .retryLater(reason: "InternalServerError")),
        (503, "", .retryLater(reason: "HTTP 503")),
    ]

    @Test(arguments: outcomes)
    func `Each APNs answer maps to its outcome`(_ status: Int, _ body: String, _ expected: APNsOutcome) {
        #expect(APNsClient.outcome(status: status, body: Data(body.utf8)) == expected)
    }

    @Test func `An expired provider token is renewed once`() async {
        let apns = FakeAPNs()
        apns.answer(403, #"{"reason":"ExpiredProviderToken"}"#)
        let client = APNsClient(transport: apns, tokens: APNsTokens(), now: { Self.t0 })
        #expect(await client.send(Self.notification(.alert), key: Self.key, environment: .production) == .sent)
        #expect(apns.requests.count == 2)
        #expect(apns.requests[0].header("authorization") != apns.requests[1].header("authorization"))

        apns.answer(403, #"{"reason":"ExpiredProviderToken"}"#)
        apns.answer(403, #"{"reason":"ExpiredProviderToken"}"#)
        #expect(await client.send(Self.notification(.alert), key: Self.key, environment: .production)
            == .keyRefused(reason: "ExpiredProviderToken"))
    }
}

/// Runs `body` with the application's server listening on a free loopback port, stopped afterwards.
func withRunningServer(_ app: Application, _ body: (Int) async throws -> Void) async throws {
    try await app.asyncBoot()
    try await app.server.start(address: .hostname("127.0.0.1", port: 0))
    do {
        let port = try #require(app.http.server.shared.localAddress?.port)
        try await body(port)
    } catch {
        await app.server.shutdown()
        throw error
    }
    await app.server.shutdown()
}

extension Data {
    init?(base64URL: String) {
        var b = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}

extension DatabaseTests {
    @Suite struct PushTests {
        let base = SubscriptionTests()
        let apns = FakeAPNs()
        static let keyA = P256.Signing.PrivateKey(), keyB = P256.Signing.PrivateKey()
        static let tokenA = String(repeating: "a1", count: 32), tokenB = String(repeating: "b2", count: 32)

        var dependencies: Dependencies {
            var d = base.dependencies
            d.apnsTransport = apns
            d.apnsCredential = { name in
                switch name {
                case "apns-\(AppAttestFixture.teamA)-KEYAAAAAA1": Self.keyA.pemRepresentation
                case "apns-\(AppAttestFixture.teamB)-KEYBBBBBB2": Self.keyB.pemRepresentation
                default: nil
                }
            }
            d.stream.defaultPing = .milliseconds(200)
            return d
        }

        func withPushApp(_ body: (Application) async throws -> Void) async throws {
            try await withTestApp(config: try TestEnvironment.config(["APNS_ENABLED": "true"]),
                                  dependencies: dependencies, body)
        }

        /// Two apps of two teams, each with its key; device A (alpha, production) and device B (bravo, sandbox) with
        /// push tokens. Returns their bearer tokens.
        func prepare(_ app: Application) async throws -> (String, String) {
            try await TestDatabase.reset(app)
            let now = base.clock.now
            _ = try await AppAdmin.add(slug: "alpha", teamID: AppAttestFixture.teamA, bundleID: AppAttestFixture.bundleA,
                                       allowDevelopment: false, on: app.db, now: now)
            _ = try await AppAdmin.add(slug: "bravo", teamID: AppAttestFixture.teamB, bundleID: AppAttestFixture.bundleB,
                                       allowDevelopment: false, on: app.db, now: now)
            _ = try await APNsAdmin.addKey(teamID: AppAttestFixture.teamA, keyID: "KEYAAAAAA1", credential: nil,
                                           on: app.db, now: now)
            _ = try await APNsAdmin.addKey(teamID: AppAttestFixture.teamB, keyID: "KEYBBBBBB2", credential: nil,
                                           on: app.db, now: now)
            _ = try await APNsAdmin.setApp(slug: "alpha", keyID: "KEYAAAAAA1", topic: nil, on: app.db)
            _ = try await APNsAdmin.setApp(slug: "bravo", keyID: "KEYBBBBBB2", topic: nil, on: app.db)
            await #expect(throws: CommandFailure.self) {
                _ = try await APNsAdmin.setApp(slug: "alpha", keyID: "KEYBBBBBB2", topic: nil, on: app.db)
            }
            let a = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db, now: now)
            let b = try await DeviceAdmin.create(appSlug: "bravo", label: nil, platform: nil, on: app.db, now: now)
            let ra = try await register(app, a.deviceID, token: a.token, apns: Self.tokenA, env: "production")
            let rb = try await register(app, b.deviceID, token: b.token, apns: Self.tokenB, env: "sandbox")
            #expect(ra.pushAvailable && rb.pushAvailable && rb.apnsEnvironment == "sandbox")
            return (a.token, b.token)
        }

        @discardableResult
        func register(_ app: Application, _ device: UUID, token: String, apns: String?, env: String?,
                      status: HTTPStatus = .ok) async throws -> DeviceResponse {
            var response: TestingHTTPResponse?
            try await app.testing().test(.PUT, "v1/devices/\(device.uuidString)",
                                         headers: ["Authorization": "Bearer \(token)"], beforeRequest: { req in
                try req.content.encode(DeviceUpdateRequest(apnsToken: apns, apnsEnvironment: env, appVersion: "1.0"))
            }, afterResponse: { response = $0 })
            let res = try #require(response)
            #expect(res.status == status)
            return status == .ok ? try SubscriptionTests.decode(DeviceResponse.self, res)
                : DeviceResponse(deviceID: "", apnsEnvironment: nil, pushAvailable: false)
        }

        /// What the 15 s loop does: match, wake the sockets, dispatch.
        func pass(_ app: Application) async throws {
            try await SubscriptionStore.withLock(app.db, now: base.clock.function, hub: nil) { _ in }
            await app.hub.streams.drain()
        }

        func pushSeq(_ app: Application, _ id: String) async throws -> UInt64 {
            try await (app.db as! any SQLDatabase).raw("""
                SELECT push_seq FROM subscription WHERE id = \(bind: UUID(uuidString: id)!)
                """).all().first?.decode(column: "push_seq", as: UInt64.self) ?? 0
        }

        func lastMinuteNOTAM(_ app: Application, _ number: Int, at location: String = "NWWW",
                             qCode: String = "QMXLC") async throws {
            try await SubData.write(app, [SubData.notam(number, at: location, qCode: qCode, published: base.clock.now)],
                                    now: base.clock.function)
        }

        @Test func `Each app pushes with its own key and topic, each device in its own environment`() async throws {
            try await withPushApp { app in
                let (a, b) = try await prepare(app)
                let subA = try await base.subscribe(app, token: a)
                let subB = try await base.subscribe(app, token: b)
                base.clock.advance(60)
                try await lastMinuteNOTAM(app, 5, qCode: "QMRLC")
                try await pass(app)
                let sent = apns.requests
                try #require(sent.count == 2)
                let toA = try #require(sent.first { $0.url.hasSuffix(Self.tokenA) })
                let toB = try #require(sent.first { $0.url.hasSuffix(Self.tokenB) })
                #expect(toA.url.hasPrefix("https://api.push.apple.com/"))
                #expect(toB.url.hasPrefix("https://api.sandbox.push.apple.com/"))
                #expect(toA.header("apns-topic") == AppAttestFixture.bundleA)
                #expect(toB.header("apns-topic") == AppAttestFixture.bundleB)
                #expect(toA.jwt?.header["kid"] as? String == "KEYAAAAAA1")
                #expect(toA.jwt?.claims["iss"] as? String == AppAttestFixture.teamA)
                #expect(toB.jwt?.header["kid"] as? String == "KEYBBBBBB2")
                #expect(toA.header("apns-push-type") == "alert" && toA.header("apns-collapse-id") == "NWWW A0005/26")
                let aps = try #require(toA.json["aps"] as? [String: Any])
                #expect((aps["alert"] as? [String: Any])?["title"] as? String == "NWWW · new NOTAM")
                #expect((aps["alert"] as? [String: Any])?["body"] as? String == "A0005/26 TEST 5")
                #expect(aps["interruption-level"] as? String == "time-sensitive")
                let key = try #require(toA.json["starlog"] as? [String: Any])
                #expect(key["subscriptionID"] as? String == subA.subscriptionID && key["seq"] as? Int == 1)
                #expect(try await pushSeq(app, subA.subscriptionID) == 1)
                #expect(try await pushSeq(app, subB.subscriptionID) == 1)

                // Nothing new: nothing sent.
                try await pass(app)
                #expect(apns.requests.count == 2)
            }
        }

        @Test func `An event a connected socket acknowledged is not pushed; without a socket it is`() async throws {
            try await withPushApp { app in
                let (a, _) = try await prepare(app)
                let sub = try await base.subscribe(app, token: a)
                try await withRunningServer(app) { port in
                let client = try await TestStreamClient.connect(port: port,
                                                                query: "subscription=\(sub.subscriptionID)&after=0",
                                                                token: a)
                #expect(await eventually { await app.hub.streams.count == 1 })

                base.clock.advance(60)
                try await lastMinuteNOTAM(app, 6)
                try await SubscriptionStore.withLock(app.db, now: base.clock.function, hub: app.hub.streams) { _ in }
                #expect(await eventually { client.events.count == 1 })
                #expect(await eventually {
                    try? await pass(app)
                    return (try? await pushSeq(app, sub.subscriptionID)) == 1
                })
                #expect(apns.requests.isEmpty)  // quiet while the socket delivers

                await client.close()
                #expect(await eventually { await app.hub.streams.count == 0 })
                base.clock.advance(60)
                try await lastMinuteNOTAM(app, 7)
                try await pass(app)
                #expect(apns.requests.count == 1)
                #expect(apns.requests.first?.header("apns-collapse-id") == "NWWW A0007/26")
                }
            }
        }

        @Test func `An unregistered token is marked and skipped until the app registers again`() async throws {
            try await withPushApp { app in
                let (a, _) = try await prepare(app)
                let sub = try await base.subscribe(app, token: a)
                let device = try #require(try await DeviceModel.query(on: app.db).filter(\.$apnsToken == Self.tokenA).first())
                base.clock.advance(60)
                apns.answer(410, #"{"reason":"Unregistered","timestamp":\#(Int64((base.clock.now.timeIntervalSince1970 + 1) * 1000))}"#)
                try await lastMinuteNOTAM(app, 8)
                try await pass(app)
                #expect(apns.requests.count == 1)
                let marked = try #require(try await DeviceModel.find(device.id, on: app.db))
                #expect(marked.apnsInvalidAt != nil)
                #expect(try await pushSeq(app, sub.subscriptionID) == 1)

                try await lastMinuteNOTAM(app, 9)
                try await pass(app)
                #expect(apns.requests.count == 1)  // skipped
                #expect(try await pushSeq(app, sub.subscriptionID) == 2)

                let again = try await register(app, device.id!, token: a, apns: Self.tokenA, env: "production")
                #expect(again.pushAvailable)
                try await lastMinuteNOTAM(app, 10)
                try await pass(app)
                #expect(apns.requests.count == 2)
            }
        }

        @Test func `APNs outages are retried after a backoff; stale events are dropped`() async throws {
            try await withPushApp { app in
                let (a, _) = try await prepare(app)
                let sub = try await base.subscribe(app, token: a)
                base.clock.advance(60)
                apns.answer(503)
                try await lastMinuteNOTAM(app, 11)
                try await pass(app)
                #expect(apns.requests.count == 1)
                #expect(try await pushSeq(app, sub.subscriptionID) == 0)  // not advanced
                try await pass(app)
                #expect(apns.requests.count == 1)  // backing off
                base.clock.advance(2)
                try await pass(app)
                #expect(apns.requests.count == 2)
                #expect(try await pushSeq(app, sub.subscriptionID) == 1)

                // An event older than 10 minutes when first seen is left to the next pull.
                try await lastMinuteNOTAM(app, 12)
                try await SubscriptionStore.withLock(app.db, now: base.clock.function, hub: nil) { _ in }
                base.clock.advance(601)
                await app.hub.streams.drain()
                #expect(apns.requests.count == 2)
                #expect(try await pushSeq(app, sub.subscriptionID) == 2)
            }
        }

        @Test func `Significant weather gives a background push at most every 15 minutes`() async throws {
            try await withPushApp { app in
                let (a, _) = try await prepare(app)
                _ = try await base.seed(app)
                let sub = try await base.subscribe(app, token: a)
                func metar(ceiling: Int) async throws {
                    base.clock.advance(300)
                    try await SubData.write(app, [SubData.metar("NWWW", at: base.clock.now, ceiling: ceiling)],
                                            now: base.clock.function)
                    try await pass(app)
                }
                try await metar(ceiling: 300)  // below the 400 ft limit: caution
                #expect(apns.requests.count == 1)
                let push = try #require(apns.requests.first)
                #expect(push.header("apns-push-type") == "background" && push.header("apns-priority") == "5")
                #expect((push.json["aps"] as? [String: Any])?["content-available"] as? Int == 1)
                #expect(push.json["aps"].flatMap { ($0 as? [String: Any])?["alert"] } == nil)
                try await metar(ceiling: 2000)  // back above: caution, but within 15 minutes → owed
                try await metar(ceiling: 2100)  // info
                #expect(apns.requests.count == 1)
                base.clock.advance(600)
                try await pass(app)
                #expect(apns.requests.count == 2)
                let key = try #require(apns.requests.last?.json["starlog"] as? [String: Any])
                #expect(key["seq"] as? Int == 3 && key["subscriptionID"] as? String == sub.subscriptionID)
            }
        }

        @Test func `Device registration validates, moves a token between installs, and the test push answers`()
            async throws {
            try await withPushApp { app in
                let (a, _) = try await prepare(app)
                let devA = try #require(try await DeviceModel.query(on: app.db).filter(\.$apnsToken == Self.tokenA).first())
                try await register(app, devA.id!, token: a, apns: "xyz", env: "production", status: .badRequest)
                try await register(app, devA.id!, token: a, apns: Self.tokenA, env: nil, status: .badRequest)
                try await register(app, devA.id!, token: a, apns: Self.tokenA, env: "staging", status: .badRequest)
                try await register(app, UUID(), token: a, apns: Self.tokenA, env: "production", status: .notFound)

                // A reinstall: a new device of the same app takes the token over.
                let other = try await DeviceAdmin.create(appSlug: "alpha", label: nil, platform: nil, on: app.db,
                                                         now: base.clock.now)
                try await register(app, other.deviceID, token: other.token, apns: Self.tokenA.uppercased(),
                                   env: "production")
                #expect(try await DeviceModel.find(devA.id, on: app.db)?.apnsToken == nil)
                #expect(try await DeviceModel.find(other.deviceID, on: app.db)?.apnsToken == Self.tokenA)

                func test(_ token: String, _ device: UUID) async throws -> (HTTPStatus, PushTestResponse?) {
                    var out: (HTTPStatus, PushTestResponse?) = (.ok, nil)
                    try await app.testing().test(.POST, "v1/devices/\(device.uuidString)/push-test",
                                                 headers: ["Authorization": "Bearer \(token)"]) { res in
                        out = (res.status, res.status == .ok ? try SubscriptionTests.decode(PushTestResponse.self, res) : nil)
                    }
                    return out
                }
                #expect(try await test(other.token, other.deviceID).1?.result == "sent")
                #expect(try await test(other.token, other.deviceID).0 == .tooManyRequests)
                #expect(try await test(a, devA.id!).1?.result == "no-token")
                let sent = try #require(apns.requests.last)
                #expect((sent.json["starlog"] as? [String: Any])?["kind"] as? String == "test")

                // Unregistering: no token, no push.
                let off = try await register(app, other.deviceID, token: other.token, apns: nil, env: nil)
                #expect(!off.pushAvailable)
            }
        }
    }
}
