import BlinkHubCore
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import blinkhub

/// A WebSocket client for the live tests: records text frames and the close code.
final class TestStreamClient: @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: [String] = []
    private var _ws: WebSocket?

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var events: [Event] {
        locked { _frames }.compactMap { try? WireJSON.decoder().decode(Event.self, from: Data($0.utf8)) }
    }

    var ws: WebSocket? { locked { _ws } }
    var isClosed: Bool { ws?.isClosed ?? true }
    /// The close code received, as a number.
    var closeCode: UInt16? {
        guard let code = ws?.closeCode else { return nil }
        switch code {
        case .unknown(let n): return n
        case .normalClosure: return 1000
        case .goingAway: return 1001
        default: return 0
        }
    }

    /// Connects; a refused upgrade throws the HTTP status.
    static func connect(port: Int, query: String, token: String) async throws -> TestStreamClient {
        let client = TestStreamClient()
        let onUpgrade: @Sendable (WebSocket) -> Void = { ws in
            client.locked { client._ws = ws }
            ws.onText { _, text in client.locked { client._frames.append(text) } }
        }
        do {
            try await WebSocket.connect(to: "ws://127.0.0.1:\(port)/v1/stream?\(query)",
                                        headers: ["Authorization": "Bearer \(token)"],
                                        on: MultiThreadedEventLoopGroup.singleton, onUpgrade: onUpgrade).get()
        } catch WebSocketClient.Error.invalidResponseStatus(let head) {
            throw Refused(status: Int(head.status.code))
        }
        return client
    }

    struct Refused: Error, Equatable {
        var status: Int
    }

    func close() async {
        try? await ws?.close(code: .normalClosure)
    }
}

extension DatabaseTests {
    @Suite struct StreamTests {
        let base = SubscriptionTests()

        var dependencies: Dependencies {
            var d = base.dependencies
            d.stream.defaultPing = .milliseconds(200)
            d.stream.maxPerDevice = 1
            return d
        }

        /// Runs `body` with the server listening on a free loopback port.
        func withServer(_ body: (Application, Int) async throws -> Void) async throws {
            try await withTestApp(dependencies: dependencies) { app in
                try await app.asyncBoot()
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                let port = try #require(app.http.server.shared.localAddress?.port)
                do {
                    try await body(app, port)
                } catch {
                    await app.server.shutdown()
                    throw error
                }
                await app.server.shutdown()
            }
        }

        /// The matcher, then the hub: what the 15 s loop does.
        func match(_ app: Application) async throws {
            try await SubscriptionStore.withLock(app.db, now: base.clock.function, hub: app.hub.streams) { _ in }
        }

        @Test func `A stream catches up coalesced with prevSeq, then follows live events and resumes after a gap`()
            async throws {
            try await withServer { app, port in
                let (token, _) = try await base.prepare(app)
                _ = try await base.seed(app)
                let sub = try await base.subscribe(app, token: token)
                let id = sub.subscriptionID
                for _ in 0 ..< 3 {
                    base.clock.advance(1800)
                    try await SubData.write(app, [SubData.metar("NWWW", at: base.clock.now, ceiling: 2000)],
                                            now: base.clock.function)
                    try await match(app)  // one event per METAR (between passes a product keeps its last state)
                }
                try await SubData.write(app, [SubData.notam(2, at: "NWWW", published: base.clock.now)],
                                        now: base.clock.function)
                try await match(app)

                let client = try await TestStreamClient.connect(port: port, query: "subscription=\(id)&after=0",
                                                                token: token)
                #expect(await eventually { client.events.count == 2 })
                // Three METARs coalesce into the last; prevSeq says nothing is missing.
                #expect(client.events.map(\.seq) == [3, 4])
                #expect(client.events.map(\.prevSeq) == [0, 3])
                #expect(client.events.map(\.kind) == ["metar", "notam"])
                #expect(client.events.allSatisfy { $0.item != nil })
                #expect(client.events[1].lastMinute)
                let subscriptionID = try #require(UUID(uuidString: id))
                #expect(await eventually { await app.hub.streams.ackedSeq(subscription: subscriptionID) == 4 })

                // Live: a matched event reaches the open socket.
                base.clock.advance(1800)
                try await SubData.write(app, [SubData.metar("NWWW", at: base.clock.now, ceiling: 200)],
                                        now: base.clock.function)
                try await match(app)
                #expect(await eventually { client.events.count == 3 })
                #expect(client.events.last?.seq == 5 && client.events.last?.prevSeq == 4)
                #expect(client.events.last?.significance == .caution)

                // The link drops; an event comes; the client resumes from its lastSeq.
                await client.close()
                #expect(await eventually { await app.hub.streams.count == 0 })
                try await SubData.write(app, [SubData.notam(3, at: "NWWW", published: base.clock.now)],
                                        now: base.clock.function)
                try await match(app)
                let again = try await TestStreamClient.connect(port: port, query: "subscription=\(id)&after=5&inline=0",
                                                               token: token)
                #expect(await eventually { again.events.count == 1 })
                #expect(again.events.first?.seq == 6 && again.events.first?.prevSeq == 5)
                #expect(again.events.first?.item == nil)  // inline=0: a hint

                // Pings every 200 ms are answered by the client: the socket stays open.
                try await Task.sleep(for: .milliseconds(700))
                #expect(!again.isClosed)
                await again.close()
            }
        }

        @Test func `Refusals come before the upgrade as HTTP statuses`() async throws {
            try await withServer { app, port in
                let (token, other) = try await base.prepare(app)
                _ = try await base.seed(app)
                let id = try await base.subscribe(app, token: token).subscriptionID
                func status(_ query: String, token: String) async -> Int? {
                    do {
                        let c = try await TestStreamClient.connect(port: port, query: query, token: token)
                        await c.close()
                        return 101
                    } catch let refused as TestStreamClient.Refused {
                        return refused.status
                    } catch {
                        return nil
                    }
                }
                #expect(await status("subscription=\(id)&after=0", token: "not-a-token") == 401)
                #expect(await status("subscription=\(id)&after=0", token: other) == 404)
                #expect(await status("subscription=\(id)&after=7", token: token) == 409)
                #expect(await status("subscription=\(id)&after=0&ping=5", token: token) == 400)
                #expect(await status("subscription=\(id)", token: token) == 400)
                try await (app.db as! any SQLDatabase).raw("""
                    UPDATE subscription SET last_seq = 9, purged_seq = 4
                    """).run()
                #expect(await status("subscription=\(id)&after=3", token: token) == 410)
                #expect(await status("subscription=\(id)&after=4", token: token) == 101)

                // Without an upgrade the route says so.
                try await app.testing().test(.GET, "v1/stream?subscription=\(id)&after=0",
                                             headers: ["Authorization": "Bearer \(token)"]) { res in
                    #expect(res.status == .badRequest)
                    #expect(res.body.string.contains("upgrade_required"))
                }
                // A refused upgrade closes its connection (Vapor cannot reuse it), refusals from authentication too.
                let nonce = Data((0 ..< 16).map { UInt8($0) }).base64EncodedString()
                for (query, bearer, status) in [("after=0", "not-a-token", HTTPStatus.unauthorized),
                                                 ("after=99", token, .conflict)] {
                    try await app.testing().test(.GET, "v1/stream?subscription=\(id)&\(query)", headers: [
                        "Authorization": "Bearer \(bearer)", "Connection": "Upgrade", "Upgrade": "websocket",
                        "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": nonce,
                    ]) { res in
                        #expect(res.status == status)
                        #expect(res.headers[.connection] == ["close"])
                        #expect(res.headers.contentType == .json)
                    }
                }
            }
        }

        @Test func `A newer socket replaces the older, limits apply per device, a deleted subscription closes it`()
            async throws {
            try await withServer { app, port in
                let (token, _) = try await base.prepare(app)
                let id = try await base.subscribe(app, token: token).subscriptionID
                let second = try await base.subscribe(app, token: token, key: "flight-2").subscriptionID
                let first = try await TestStreamClient.connect(port: port, query: "subscription=\(id)&after=0",
                                                               token: token)
                #expect(await eventually { await app.hub.streams.count == 1 })
                let newer = try await TestStreamClient.connect(port: port, query: "subscription=\(id)&after=0",
                                                               token: token)
                #expect(await eventually { first.isClosed })
                #expect(first.closeCode == StreamClose.replaced)

                // maxPerDevice is 1 in these tests: another subscription's socket is refused.
                await #expect(throws: TestStreamClient.Refused(status: 429)) {
                    _ = try await TestStreamClient.connect(port: port, query: "subscription=\(second)&after=0",
                                                           token: token)
                }

                let res = try await SubscriptionTests.send(app, .DELETE, "v1/subscriptions/flight-1", token: token)
                #expect(res.status == .noContent)
                #expect(await eventually { newer.isClosed })
                #expect(newer.closeCode == StreamClose.gone)
            }
        }
    }
}
