import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit

/// The bot side of the Telegram module (plan §9.2, §17 task 13): long polling, the commands, the chat table.
struct TelegramBot: Sendable {
    let api: any TelegramAPI
    let database: any Database
    let allowedChatIDs: Set<Int64>
    let now: @Sendable () -> Date
    let logger: Logger

    static let pollTimeout = 50
    static let allowedUpdates = ["message", "my_chat_member"]
    static let maxWatchesPerChat = 50
    /// `worker_state` row holding the next update offset, so that a restart does not answer a command twice.
    static let offsetState = "telegram-updates"

    static let commands = [
        TelegramBotCommand(command: "watch", description: "Watch an airport: /watch NFFN [metar|taf|all]"),
        TelegramBotCommand(command: "unwatch", description: "Stop watching an airport: /unwatch NFFN"),
        TelegramBotCommand(command: "list", description: "List the watched airports"),
        TelegramBotCommand(command: "wx", description: "Latest METAR and TAF: /wx NFFN"),
        TelegramBotCommand(command: "help", description: "How to use this bot"),
    ]

    static let help = """
        blinkHub weather bot. Reports come from NOAA; raw text is authoritative.
        /watch NFFN [metar|taf|all] – send new reports of an airport here
        /unwatch NFFN – stop
        /list – watched airports
        /wx NFFN – latest METAR and TAF now
        """

    var sql: any SQLDatabase { database as! any SQLDatabase }

    /// Registers the commands, then polls until cancelled; failures back off from 5 s to 2 min.
    func loop() async {
        var delay: Duration = .seconds(5)
        while !Task.isCancelled {
            do {
                let me = try await api.getMe()
                try await api.deleteWebhook()  // long polling and a webhook exclude each other
                try await api.setMyCommands(Self.commands)
                logger.info("telegram bot @\(me.username ?? "?") polling")
                while !Task.isCancelled {
                    try await pollOnce()
                    delay = .seconds(5)
                }
            } catch is CancellationError {
                return
            } catch {
                logger.warning("telegram polling failed: \(error)")
                do { try await Task.sleep(for: delay) } catch { return }
                delay = min(delay * 2, .seconds(120))
            }
        }
    }

    /// One `getUpdates` call and the handling of what it returned. The offset is stored before handling, so a crash
    /// loses at most one batch instead of answering it twice.
    func pollOnce(timeout: Int = TelegramBot.pollTimeout) async throws {
        let offset = try await storedOffset()
        let updates = try await api.getUpdates(offset: offset, timeout: timeout, allowedUpdates: Self.allowedUpdates)
        guard let last = updates.map(\.updateId).max() else { return }
        try await storeOffset(last + 1)
        for update in updates.sorted(by: { $0.updateId < $1.updateId }) {
            do {
                try await handle(update)
            } catch {
                logger.warning("telegram update \(update.updateId) failed: \(error)")
            }
        }
    }

    func handle(_ update: TelegramUpdate) async throws {
        if let member = update.myChatMember {
            try await upsertChat(member.chat, language: nil)
            let gone = member.newChatMember.status == "kicked" || member.newChatMember.status == "left"
            try await sql.raw("""
                UPDATE telegram_chat SET blocked_at = \(bind: gone ? now() : nil) WHERE chat_id = \(bind: member.chat.id)
                """).run()
            return
        }
        guard let message = update.message else { return }
        if let newID = message.migrateToChatId {
            try await TelegramChats.migrate(from: message.chat.id, to: newID, on: sql)
            return
        }
        guard let text = message.text, text.hasPrefix("/") else { return }
        let chat = message.chat
        guard allowedChatIDs.isEmpty || allowedChatIDs.contains(chat.id) else {
            logger.info("telegram: command from a chat not on the allow-list")
            try await reply(chat.id, "This bot is private. Chat id: \(chat.id)")
            return
        }
        try await upsertChat(chat, language: message.from?.languageCode)
        try await reply(chat.id, try await answer(text, chatID: chat.id))
    }

    /// The HTML answer to one command line.
    func answer(_ text: String, chatID: Int64) async throws -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        // `/watch@SomeBot NFFN` in groups.
        let command = words.first.map { String($0.dropFirst().prefix { $0 != "@" }).lowercased() } ?? ""
        let args = words.dropFirst().map { $0.uppercased() }
        switch command {
        case "start", "help":
            return TelegramHTML.escape(Self.help)
        case "watch":
            guard let icao = args.first, isICAO(icao) else { return "Usage: /watch NFFN [metar|taf|all]" }
            let kinds: String
            switch args.dropFirst().first ?? "ALL" {
            case "METAR": kinds = "metar"
            case "TAF": kinds = "taf"
            case "ALL": kinds = "metar,taf"
            default: return "Usage: /watch NFFN [metar|taf|all]"
            }
            let count = try await sql.raw("""
                SELECT COUNT(*) AS n FROM telegram_watch WHERE chat_id = \(bind: chatID) AND icao <> \(bind: icao)
                """).all().first?.decode(column: "n", as: Int.self) ?? 0
            guard count < Self.maxWatchesPerChat else { return "At most \(Self.maxWatchesPerChat) airports per chat." }
            try await sql.raw("""
                INSERT INTO telegram_watch (chat_id, icao, kinds, created_at)
                VALUES (\(bind: chatID), \(bind: icao), \(bind: kinds), \(bind: now()))
                ON DUPLICATE KEY UPDATE kinds = VALUES(kinds)
                """).run()
            return "Watching \(icao) (\(kinds.replacingOccurrences(of: ",", with: ", ")))."
        case "unwatch":
            guard let icao = args.first, isICAO(icao) else { return "Usage: /unwatch NFFN" }
            try await sql.raw("DELETE FROM telegram_watch WHERE chat_id = \(bind: chatID) AND icao = \(bind: icao)").run()
            return "No longer watching \(icao)."
        case "list":
            let rows = try await sql.raw("""
                SELECT icao, kinds FROM telegram_watch WHERE chat_id = \(bind: chatID) ORDER BY icao
                """).all()
            guard !rows.isEmpty else { return "No airport watched. /watch NFFN to start." }
            return try rows.map {
                "\(try $0.decode(column: "icao", as: String.self)) (\(try $0.decode(column: "kinds", as: String.self)))"
            }.joined(separator: "\n")
        case "wx":
            guard let icao = args.first, isICAO(icao) else { return "Usage: /wx NFFN" }
            let reports = try await TelegramReports.latest(icao, on: sql)
            guard !reports.isEmpty else { return "No current METAR or TAF for \(icao)." }
            return reports.map { $0.html(reference: now()) }.joined(separator: "\n\n")
        default:
            return "Unknown command. /help lists them."
        }
    }

    private func reply(_ chatID: Int64, _ html: String) async throws {
        do {
            try await api.sendMessage(chatID: chatID, html: html)
        } catch TelegramError.api(403, _, _, _) {
            try await sql.raw("UPDATE telegram_chat SET blocked_at = \(bind: now()) WHERE chat_id = \(bind: chatID)").run()
        }
    }

    private func upsertChat(_ chat: TelegramChat, language: String?) async throws {
        try await sql.raw("""
            INSERT INTO telegram_chat (chat_id, chat_type, title, language, created_at, last_seen_at)
            VALUES (\(bind: chat.id), \(bind: String(chat.type.prefix(12))), \(bind: chat.title.map { String($0.prefix(255)) }),
              \(bind: language.map { String($0.prefix(8)) }), \(bind: now()), \(bind: now()))
            ON DUPLICATE KEY UPDATE chat_type = VALUES(chat_type), title = VALUES(title),
              language = COALESCE(VALUES(language), language), last_seen_at = VALUES(last_seen_at), blocked_at = NULL
            """).run()
    }

    private func storedOffset() async throws -> Int64? {
        let row = try await sql.raw("SELECT change_seq FROM worker_state WHERE name = \(bind: Self.offsetState)").all().first
        return try row.map { Int64(try $0.decode(column: "change_seq", as: UInt64.self)) }
    }

    private func storeOffset(_ offset: Int64) async throws {
        try await sql.raw("""
            INSERT INTO worker_state (name, change_seq, updated_at)
            VALUES (\(bind: Self.offsetState), \(bind: UInt64(max(offset, 0))), \(bind: now()))
            ON DUPLICATE KEY UPDATE change_seq = VALUES(change_seq), updated_at = VALUES(updated_at)
            """).run()
    }
}

enum TelegramChats {
    /// A group became a supergroup: its watches follow it (`ON UPDATE CASCADE`). If the new chat already exists, the
    /// old one is dropped instead.
    static func migrate(from old: Int64, to new: Int64, on sql: any SQLDatabase) async throws {
        let exists = try await sql.raw("SELECT chat_id FROM telegram_chat WHERE chat_id = \(bind: new)").all().first != nil
        if exists {
            try await sql.raw("DELETE FROM telegram_chat WHERE chat_id = \(bind: old)").run()
        } else {
            try await sql.raw("""
                UPDATE telegram_chat SET chat_id = \(bind: new), chat_type = 'supergroup' WHERE chat_id = \(bind: old)
                """).run()
        }
    }
}

/// One stored METAR or TAF as a chat message section.
struct TelegramReport: Sendable {
    var kind: String
    var station: String
    var raw: String
    var issuedAt: Date

    /// `<b>NFFN METAR 020500Z</b>`, the one-line summary, then the raw text in `<pre>`.
    func html(reference: Date) -> String {
        let c = Calendar.utc.dateComponents([.day, .hour, .minute], from: issuedAt)
        let time = String(format: "%02d%02d%02dZ", c.day!, c.hour!, c.minute!)
        var summary: String?
        if kind == "metar" {
            summary = WeatherTextDecoder.metar(raw: raw, observedAt: issuedAt).map(WeatherSummary.metar)
        } else {
            summary = WeatherTextDecoder.taf(raw: raw, issuedAt: issuedAt, reference: reference).map(WeatherSummary.taf)
        }
        var lines = ["<b>\(TelegramHTML.escape("\(station) \(kind.uppercased()) \(time)"))</b>"]
        if let summary { lines.append(TelegramHTML.escape(summary)) }
        lines.append("<pre>\(TelegramHTML.escape(raw))</pre>")
        return lines.joined(separator: "\n")
    }
}

enum TelegramReports {
    /// The active METAR and TAF of a station.
    static func latest(_ icao: String, on sql: any SQLDatabase) async throws -> [TelegramReport] {
        try await sql.raw("""
            SELECT kind, location_icao, raw, issued_at FROM product
            WHERE kind IN ('metar', 'taf') AND status = 'active' AND location_icao = \(bind: icao)
            ORDER BY kind, issued_at DESC
            """).all().map(report)
    }

    static func report(_ row: any SQLRow) throws -> TelegramReport {
        TelegramReport(kind: try row.decode(column: "kind", as: String.self),
                       station: try row.decode(column: "location_icao", as: String.self),
                       raw: try row.decode(column: "raw", as: String.self),
                       issuedAt: try row.decode(column: "issued_at", as: Date.self))
    }
}

extension Calendar {
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
}
