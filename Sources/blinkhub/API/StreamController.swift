import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /v1/stream?subscription=<id>&after=<seq>[&ping=<s>][&inline=0]` (contract §7, plan §20 task 7): a WebSocket of
/// the subscription's events. Everything is checked before the upgrade, so refusals are plain HTTP with the contract's
/// error body: `400`, `401`, `404`, `409`, `410`, `429`, `503`.
struct StreamController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        routes.get("stream", use: open)
    }

    func open(req: Request) async throws -> Response {
        let device = try req.auth.require(DeviceSession.self)
        guard req.headers[.upgrade].contains(where: { $0.lowercased() == "websocket" }) else {
            throw APIError(status: .badRequest, code: "upgrade_required", message: "a WebSocket upgrade is required")
        }
        let id = try SubscriptionController.subscriptionID(req.query[String.self, at: "subscription"])
        guard let afterText = req.query[String.self, at: "after"], let after = UInt64(afterText) else {
            throw APIError.badRequest("after is a sequence number")
        }
        let hub = req.hub.streams
        let settings = hub.settings
        var interval = settings.defaultPing
        if let text = req.query[String.self, at: "ping"] {
            guard let seconds = Int(text), settings.pingRange.contains(seconds) else {
                throw APIError.badRequest(
                    "ping is \(settings.pingRange.lowerBound) to \(settings.pingRange.upperBound) seconds")
            }
            interval = .seconds(seconds)
        }
        let inline = req.query[String.self, at: "inline"] == nil ? true : try SubscriptionController.flag(req, "inline")

        // Catch up first, like /changes, so the position is checked against everything stored before the request.
        _ = try await SubscriptionStore.withLock(req.db, now: req.hub.now, hub: hub) { sql in
            let record = try await SubscriptionController.owned(id, by: device.deviceID, sql)
            try EventReader.check(after: after, record: record)
            return record.lastSeq
        }
        if let refusal = await hub.admit(device: device.deviceID, subscription: id) { throw refusal }

        let source = DatabaseStreamSource(database: req.application.db, subscriptionID: id, tokenID: device.tokenID,
                                          inline: inline, limit: settings.batch, now: req.hub.now)
        let logger = req.logger
        let pingInterval = interval
        return req.webSocket(maxFrameSize: 1024, shouldUpgrade: { _ in [:] }, onUpgrade: { _, ws in
            let session = StreamSession(subscriptionID: id, deviceID: device.deviceID, after: after,
                                        socket: LiveSocket(ws: ws), source: source, pingInterval: pingInterval,
                                        settings: settings)
            ws.onPong { _, data in await session.pong(Data(buffer: data)) }
            ws.onClose.whenComplete { _ in session.socketClosed() }
            await hub.register(session)
            await session.run()
            await hub.unregister(session)
            let code = await session.closeCode ?? 0
            logger.debug("stream closed: \(code)")
        })
    }
}

/// Every answer of the stream route other than `101` carries `Connection: close`. Vapor 4 leaves a connection
/// unusable after an upgrade request answered without upgrading (its HTTP decoder has switched to the upgraded
/// protocol), and Apache reuses backend connections: without this, every request after a refusal on that connection
/// hangs until the proxy timeout. Errors are rendered here so the header reaches refusals from authentication too.
struct StreamRefusalMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response: Response
        do {
            response = try await next.respond(to: request)
        } catch {
            response = ContractErrorMiddleware.response(for: error, request: request)
        }
        if response.status != .switchingProtocols {
            response.headers.replaceOrAdd(name: .connection, value: "close")
        }
        return response
    }
}

/// A Vapor WebSocket as a stream socket.
struct LiveSocket: StreamSocket {
    let ws: WebSocket

    func send(_ text: String) async throws { try await ws.send(text) }

    func ping(_ data: Data) async throws { try await ws.sendPing(data) }

    /// Sends the close frame. A peer that never answers it is dropped by websocket-kit's ping timeout, which closes
    /// the channel itself (the only public way to do so).
    func close(code: UInt16) async {
        let ws = self.ws
        ws.pingInterval = .seconds(5)
        Task { try? await ws.close(code: .init(codeNumber: Int(code))) }
    }
}

/// The database behind a stream socket.
struct DatabaseStreamSource: StreamSource {
    let database: any Database
    let subscriptionID: UUID
    let tokenID: UUID
    let inline: Bool
    let limit: Int
    let now: @Sendable () -> Date

    func page(after: UInt64) async throws -> StreamPage {
        let sql = database as! any SQLDatabase
        guard let record = try await SubscriptionStore.find(id: subscriptionID, sql) else {
            return StreamPage(events: [], lastSeq: after, more: false, state: .gone)
        }
        guard after >= record.purgedSeq else {
            return StreamPage(events: [], lastSeq: after, more: false, state: .purged)
        }
        let page = try await EventReader.read(subscriptionID, after: after, inline: inline, limit: limit, on: sql)
        let ended = !record.isLive(at: now()) && !page.more && page.lastSeq >= record.lastSeq
            && record.expiredAt != nil
        return StreamPage(events: page.events, lastSeq: page.lastSeq, more: page.more, state: ended ? .ended : .live)
    }

    func tokenValid() async throws -> Bool {
        try await BearerAuthenticator.isValid(tokenID: tokenID, on: database as! any SQLDatabase, now: now())
    }
}

/// Closes every stream socket with `1001` when the server shuts down.
struct StreamLifecycle: LifecycleHandler {
    func shutdownAsync(_ app: Application) async {
        await app.hub.streams.closeAll(code: StreamClose.goingAway)
    }
}
