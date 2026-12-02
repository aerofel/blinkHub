import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit

/// Sends new METARs and TAFs of watched stations to the chats watching them (plan §9.2, §17 task 14).
///
/// Reads the products past its `worker_state` position (the current change number on its first run: no backlog), one
/// message per chat per pass. At most one message per second per chat and 25 per second in total; a `429` waits its
/// `retry_after` and retries once; a `403` (bot blocked or removed) marks the chat blocked; a group migration moves
/// the chat and retries.
struct TelegramNotifier: Sendable {
    let api: any TelegramAPI
    let database: any Database
    let allowedChatIDs: Set<Int64>
    let now: @Sendable () -> Date
    let logger: Logger
    var interval: Duration = .seconds(30)
    /// Pauses between sends; tests set them to zero.
    var perChatGap: Duration = .seconds(1)
    var globalGap: Duration = .milliseconds(40)

    static let state = "telegram-notifier"
    /// Telegram's limit is 4096 characters; sections are packed below it.
    static let maxMessage = 3900

    var sql: any SQLDatabase { database as! any SQLDatabase }

    func loop() async {
        while !Task.isCancelled {
            do {
                try await runOnce()
            } catch is CancellationError {
                return
            } catch {
                logger.warning("telegram notifier failed: \(error)")
            }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    /// One pass. Returns the number of messages sent.
    @discardableResult
    func runOnce() async throws -> Int {
        let current = try await NotamQuery.changeSeq(sql)
        guard let position = try await storedPosition() else {
            try await storePosition(current)
            return 0
        }
        guard current > position else { return 0 }
        let rows = try await sql.raw("""
            SELECT w.chat_id, p.kind, p.location_icao, p.raw, p.issued_at
            FROM product p
            JOIN telegram_watch w ON w.icao = p.location_icao
            JOIN telegram_chat c ON c.chat_id = w.chat_id
            WHERE p.kind IN ('metar', 'taf') AND p.status = 'active'
              AND p.change_seq > \(bind: position) AND p.change_seq <= \(bind: current)
              AND FIND_IN_SET(p.kind, w.kinds) > 0 AND c.blocked_at IS NULL
            ORDER BY w.chat_id, p.change_seq
            """).all()
        var perChat: [(chat: Int64, sections: [String])] = []
        let reference = now()
        for row in rows {
            let chat = try row.decode(column: "chat_id", as: Int64.self)
            guard allowedChatIDs.isEmpty || allowedChatIDs.contains(chat) else { continue }
            let section = try TelegramReports.report(row).html(reference: reference)
            if perChat.last?.chat == chat { perChat[perChat.count - 1].sections.append(section) } else {
                perChat.append((chat, [section]))
            }
        }
        var sent = 0
        for (chat, sections) in perChat {
            for (i, message) in Self.pack(sections).enumerated() {
                if i > 0 { try await Task.sleep(for: perChatGap) }
                if try await send(chat, message) { sent += 1 } else { break }
                try await Task.sleep(for: globalGap)
            }
        }
        try await storePosition(current)
        return sent
    }

    /// Sections joined by blank lines into messages under the size limit.
    static func pack(_ sections: [String]) -> [String] {
        var messages: [String] = []
        var currentMessage = ""
        for s in sections {
            let section = String(s.prefix(maxMessage))
            if currentMessage.isEmpty {
                currentMessage = section
            } else if currentMessage.count + 2 + section.count <= maxMessage {
                currentMessage += "\n\n" + section
            } else {
                messages.append(currentMessage)
                currentMessage = section
            }
        }
        if !currentMessage.isEmpty { messages.append(currentMessage) }
        return messages
    }

    /// Sends one message; false when the chat cannot receive (blocked, gone, or failing).
    private func send(_ chat: Int64, _ html: String, retried: Bool = false) async throws -> Bool {
        do {
            try await api.sendMessage(chatID: chat, html: html)
            return true
        } catch TelegramError.api(let code, _, let retryAfter, let migrateTo) {
            if let migrateTo, !retried {
                try await TelegramChats.migrate(from: chat, to: migrateTo, on: sql)
                return try await send(migrateTo, html, retried: true)
            }
            if code == 429, let retryAfter, !retried {
                try await Task.sleep(for: .seconds(min(retryAfter, 300)))
                return try await send(chat, html, retried: true)
            }
            if code == 403 {
                try await sql.raw("UPDATE telegram_chat SET blocked_at = \(bind: now()) WHERE chat_id = \(bind: chat)").run()
            }
            logger.warning("telegram send failed: \(code)")
            return false
        } catch let error as TelegramError {
            logger.warning("telegram send failed: \(error)")
            return false
        }
    }

    private func storedPosition() async throws -> UInt64? {
        try await sql.raw("SELECT change_seq FROM worker_state WHERE name = \(bind: Self.state)").all().first?
            .decode(column: "change_seq", as: UInt64.self)
    }

    private func storePosition(_ seq: UInt64) async throws {
        try await sql.raw("""
            INSERT INTO worker_state (name, change_seq, updated_at) VALUES (\(bind: Self.state), \(bind: seq), \(bind: now()))
            ON DUPLICATE KEY UPDATE change_seq = VALUES(change_seq), updated_at = VALUES(updated_at)
            """).run()
    }
}

/// Operations messages to `TELEGRAM_OPS_CHAT_ID` (plan §9.2, §17 task 15): instance start, a feed reaching
/// `threshold` consecutive failures, and its recovery. Failures to send are logged, never thrown.
struct OpsAlerter: Sendable {
    let api: any TelegramAPI
    let chatID: Int64
    let instance: String
    let logger: Logger
    static let threshold = 3

    func send(_ text: String) async {
        do {
            try await api.sendMessage(chatID: chatID, html: TelegramHTML.escape("blinkHub \(instance): \(text)"))
        } catch {
            logger.warning("ops alert not sent: \(error)")
        }
    }

    /// Called after every feed run with the consecutive failures before and after it.
    func feedRan(_ feed: String, failuresBefore: Int, failuresAfter: Int) async {
        if failuresAfter == Self.threshold {
            await send("feed \(feed) failed \(failuresAfter) times in a row")
        } else if failuresAfter == 0, failuresBefore >= Self.threshold {
            await send("feed \(feed) recovered after \(failuresBefore) failures")
        }
    }
}
