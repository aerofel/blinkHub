import BlinkHubCore
import Foundation

/// Close codes of the stream (plan §20, contract §7).
enum StreamClose {
    /// Server restart or shutdown: reconnect.
    static let goingAway: UInt16 = 1001
    /// Internal error: reconnect with backoff.
    static let internalError: UInt16 = 1011
    /// A newer socket for the same subscription took over: stop this one.
    static let replaced: UInt16 = 4001
    /// The token is no longer valid: renew it, then reconnect.
    static let unauthorized: UInt16 = 4401
    /// The subscription was deleted, has ended (after its `subscription.expired` event) or was purged: stop.
    static let gone: UInt16 = 4404
    /// No pong in time, or a batch not written in time: reconnect.
    static let timeout: UInt16 = 4408
    /// Events after the socket's position were purged: load the snapshot.
    static let sequenceExpired: UInt16 = 4410
}

/// The socket a session writes to (a protocol so that tests can drive a session without a network).
protocol StreamSocket: Sendable {
    func send(_ text: String) async throws
    func ping(_ data: Data) async throws
    func close(code: UInt16) async
}

/// One read of a subscription's events for a socket.
struct StreamPage: Sendable {
    enum State: Sendable, Equatable {
        case live
        /// The subscription expired and its last event is in this page.
        case ended
        /// The subscription no longer exists.
        case gone
        /// Events after the position were purged.
        case purged
    }

    var events: [Event]
    var lastSeq: UInt64
    var more: Bool
    var state: State
}

/// Where a session reads from (the database in production).
protocol StreamSource: Sendable {
    func page(after: UInt64) async throws -> StreamPage
    func tokenValid() async throws -> Bool
}

/// Timing and limits of the stream (plan §20). Tests shorten the intervals.
struct StreamSettings: Sendable {
    var defaultPing: Duration = .seconds(30)
    /// Accepted values of `ping=` (seconds).
    var pingRange: ClosedRange<Int> = 30 ... 300
    var writeTimeout: Duration = .seconds(30)
    var tokenRecheck: Duration = .seconds(300)
    /// Events not acknowledged by a pong this long after they were written to the database follow the push rules.
    var ackGrace: TimeInterval = 20
    var maxPerDevice = 4
    var maxTotal = 1000
    var batch = 300
}

struct StreamTimeout: Error {}

/// One open stream socket (plan §20 task 7): catch-up, live batches, `prevSeq`, pings with an idle timeout, pong
/// acknowledgement, token re-check, close codes.
///
/// Every ping carries the `seq` of the last frame written before it; the pong echoes it, which proves (TCP keeps
/// order) that the client received every frame up to that `seq`: `ackedSeq`. The push dispatcher does not push what a
/// socket acknowledged.
actor StreamSession {
    nonisolated let id = UUID()
    nonisolated let subscriptionID: UUID
    nonisolated let deviceID: UUID

    private let socket: any StreamSocket
    private let source: any StreamSource
    private let pingInterval: Duration
    private let settings: StreamSettings
    private let encoder = WireJSON.encoder()

    /// The highest `seq` covered by the frames written.
    private(set) var sentSeq: UInt64
    /// The highest `seq` the client confirmed with a pong.
    private(set) var ackedSeq: UInt64
    private var lastFrameSeq: UInt64
    /// Since when a ping has been waiting for its pong.
    private var unansweredSince: ContinuousClock.Instant?
    private(set) var closeCode: UInt16?

    private let wakes: AsyncStream<Void>
    private let wakeContinuation: AsyncStream<Void>.Continuation

    init(subscriptionID: UUID, deviceID: UUID, after: UInt64, socket: any StreamSocket, source: any StreamSource,
         pingInterval: Duration, settings: StreamSettings) {
        self.subscriptionID = subscriptionID
        self.deviceID = deviceID
        self.socket = socket
        self.source = source
        self.pingInterval = pingInterval
        self.settings = settings
        sentSeq = after
        ackedSeq = after
        lastFrameSeq = after
        (wakes, wakeContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// New events may exist: read and send them.
    nonisolated func wake() { wakeContinuation.yield() }

    /// A pong: its payload is the `seq` of the ping.
    func pong(_ data: Data) {
        unansweredSince = nil
        if let seq = UInt64(String(decoding: data, as: UTF8.self)) {
            ackedSeq = max(ackedSeq, min(seq, sentSeq))
        }
    }

    /// Closes the socket with `code` (once).
    func close(_ code: UInt16) async {
        guard closeCode == nil else { return }
        closeCode = code
        wakeContinuation.finish()
        await socket.close(code: code)
    }

    /// The peer closed or the connection dropped.
    nonisolated func socketClosed() {
        Task { await self.markClosed() }
    }

    private func markClosed() {
        if closeCode == nil { closeCode = 1000 }
        wakeContinuation.finish()
    }

    /// Runs until the socket closes.
    func run() async {
        wake()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.pumpLoop() }
            group.addTask { await self.pingLoop() }
            group.addTask { await self.tokenLoop() }
            await group.next()
            group.cancelAll()
        }
        wakeContinuation.finish()
    }

    private func pumpLoop() async {
        for await _ in wakes {
            guard closeCode == nil else { return }
            await pump()
        }
    }

    /// Sends everything after `sentSeq`, a batch at a time, each batch followed by an acknowledging ping.
    func pump() async {
        do {
            while closeCode == nil {
                let page = try await source.page(after: sentSeq)
                for var event in page.events {
                    event.prevSeq = lastFrameSeq
                    lastFrameSeq = event.seq
                    let text = String(decoding: try encoder.encode(event), as: UTF8.self)
                    try await timed { try await self.socket.send(text) }
                }
                if page.lastSeq > sentSeq {
                    sentSeq = page.lastSeq
                    try await sendPing()
                }
                switch page.state {
                case .gone, .ended: return await close(StreamClose.gone)
                case .purged: return await close(StreamClose.sequenceExpired)
                case .live: break
                }
                if !page.more { return }
            }
        } catch is StreamTimeout {
            await close(StreamClose.timeout)
        } catch {
            await close(StreamClose.internalError)
        }
    }

    private func sendPing() async throws {
        let data = Data(String(sentSeq).utf8)
        if unansweredSince == nil { unansweredSince = .now }
        try await timed { try await self.socket.ping(data) }
    }

    /// A ping every interval; a ping still unanswered when the next one is due closes the socket.
    private func pingLoop() async {
        while closeCode == nil {
            do { try await Task.sleep(for: pingInterval) } catch { return }
            guard closeCode == nil else { return }
            if let since = unansweredSince, since.duration(to: .now) >= pingInterval {
                return await close(StreamClose.timeout)
            }
            do {
                try await sendPing()
            } catch {
                return await close(StreamClose.timeout)
            }
        }
    }

    private func tokenLoop() async {
        while closeCode == nil {
            do { try await Task.sleep(for: settings.tokenRecheck) } catch { return }
            guard closeCode == nil else { return }
            if (try? await source.tokenValid()) == false {
                return await close(StreamClose.unauthorized)
            }
        }
    }

    /// Runs a write with the write timeout. The write itself cannot be cancelled; it ends when the socket closes.
    private func timed(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try await withTimeout(settings.writeTimeout, operation)
    }
}

/// Runs `operation` and throws `StreamTimeout` when it has not finished after `limit`. The operation keeps running in
/// the background until it ends by itself (a socket write ends when the socket closes).
func withTimeout(_ limit: Duration, _ operation: @escaping @Sendable () async throws -> Void) async throws {
    let once = OnceFlag()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            if once.claim() { continuation.resume(throwing: StreamTimeout()) }
        }
        Task {
            let result: Result<Void, any Error>
            do {
                try await operation()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            timer.cancel()
            if once.claim() { continuation.resume(with: result) }
        }
    }
}

/// True for the first caller of `claim` only.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
