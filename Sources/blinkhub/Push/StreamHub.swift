import Fluent
import Foundation
import Logging
import SQLKit

/// Something run after every commit of the subscription lock, once the sockets are woken (the push dispatcher).
protocol AfterCommitRunner: Sendable {
    func run(streams: StreamHub) async
}

/// The open stream sockets of the process (plan §20 task 6), one per subscription, at most `maxPerDevice` per device
/// and `maxTotal` in all. `poke()` is called after every commit of the subscription lock: it wakes the sockets whose
/// subscription has new events (or ended), then runs the push dispatcher. Runs never overlap; a poke during a run
/// makes it run once more.
actor StreamHub {
    let database: any Database
    let settings: StreamSettings
    private let logger = Logger(label: "blinkhub.stream")
    private var sessions: [UUID: StreamSession] = [:]  // by subscription
    private var runner: (any AfterCommitRunner)?
    private var running = false
    private var pending = false

    init(database: any Database, settings: StreamSettings) {
        self.database = database
        self.settings = settings
    }

    func setRunner(_ runner: (any AfterCommitRunner)?) {
        self.runner = runner
    }

    var count: Int { sessions.count }

    /// Whether a new socket for this device and subscription may open; the error to answer otherwise. A socket that
    /// would replace one for the same subscription does not count.
    func admit(device: UUID, subscription: UUID) -> APIError? {
        let others = sessions.values.filter { $0.deviceID == device && $0.subscriptionID != subscription }.count
        if others >= settings.maxPerDevice {
            return APIError(status: .tooManyRequests, code: "too_many_streams",
                            message: "at most \(settings.maxPerDevice) open streams per device",
                            headers: ["Retry-After": "60"])
        }
        if sessions[subscription] == nil, sessions.count >= settings.maxTotal {
            return APIError.tryLater("too many open streams")
        }
        return nil
    }

    /// Adds a socket; an older socket of the same subscription is closed with `4001`.
    func register(_ session: StreamSession) async {
        let old = sessions.updateValue(session, forKey: session.subscriptionID)
        if let old, old !== session { await old.close(StreamClose.replaced) }
    }

    func unregister(_ session: StreamSession) {
        if sessions[session.subscriptionID] === session { sessions[session.subscriptionID] = nil }
    }

    /// The `seq` the open socket of a subscription has had acknowledged; nil without a socket.
    func ackedSeq(subscription: UUID) async -> UInt64? {
        guard let s = sessions[subscription] else { return nil }
        return await s.ackedSeq
    }

    /// Closes every socket (shutdown: `1001`).
    func closeAll(code: UInt16) async {
        let all = Array(sessions.values)
        sessions = [:]
        for s in all { await s.close(code) }
    }

    nonisolated func poke() {
        Task { await self.drain() }
    }

    /// Wakes the sockets and runs the dispatcher until no poke is pending.
    func drain() async {
        guard !running else {
            pending = true
            return
        }
        running = true
        repeat {
            pending = false
            await wakeChanged()
            if let runner { await runner.run(streams: self) }
        } while pending
        running = false
    }

    /// Wakes each socket whose subscription has events beyond what it sent, has ended, or is gone.
    private func wakeChanged() async {
        let open = Array(sessions.values)
        guard !open.isEmpty else { return }
        let sql = database as! any SQLDatabase
        do {
            var state: [UUID: (lastSeq: UInt64, ended: Bool)] = [:]
            for chunk in open.map(\.subscriptionID).chunked(500) {
                let rows = try await sql.raw("""
                    SELECT id, last_seq, expired_at FROM subscription WHERE id IN (\(binds: chunk))
                    """).all()
                for r in rows {
                    state[try r.decode(column: "id", as: UUID.self)] =
                        (try r.decode(column: "last_seq", as: UInt64.self),
                         try r.decode(column: "expired_at", as: Date?.self) != nil)
                }
            }
            for s in open {
                guard let st = state[s.subscriptionID] else {
                    s.wake()
                    continue
                }
                let sent = await s.sentSeq
                if st.ended || st.lastSeq > sent { s.wake() }
            }
        } catch {
            logger.warning("stream wake failed: \(String(describing: error).prefix(300))")
            for s in open { s.wake() }
        }
    }
}
