import BlinkHubCore
import Fluent
import Foundation
import Logging
import SQLKit
import Testing
import Vapor

@testable import blinkhub

/// A Telegram that records what it is sent and hands out queued updates; `sendMessage` errors can be scripted per chat.
final class MockTelegram: TelegramAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [TelegramUpdate] = []
    private var errors: [Int64: [TelegramError]] = [:]
    private(set) var sent: [(chat: Int64, html: String)] = []
    private(set) var offsets: [Int64?] = []

    func queue(_ update: TelegramUpdate) { lock.withLock { updates.append(update) } }
    func failNext(_ chat: Int64, _ error: TelegramError) { lock.withLock { errors[chat, default: []].append(error) } }
    var messages: [(chat: Int64, html: String)] { lock.withLock { sent } }

    func getMe() async throws -> TelegramUser { TelegramUser(id: 9, isBot: true, username: "test_bot") }
    func deleteWebhook() async throws {}
    func setMyCommands(_ commands: [TelegramBotCommand]) async throws {}

    func getUpdates(offset: Int64?, timeout: Int, allowedUpdates: [String]) async throws -> [TelegramUpdate] {
        lock.withLock {
            offsets.append(offset)
            let out = updates.filter { offset == nil || $0.updateId >= offset! }
            return out
        }
    }

    func sendMessage(chatID: Int64, html: String) async throws {
        try lock.withLock {
            if var queued = errors[chatID], !queued.isEmpty {
                let error = queued.removeFirst()
                errors[chatID] = queued
                throw error
            }
            sent.append((chatID, html))
        }
    }
}

extension DatabaseTests {
    @Suite struct TelegramTests {
        let upstream = StubUpstream()
        let clock = TestClock()
        let telegram = MockTelegram()

        var dependencies: Dependencies {
            var d = Dependencies()
            d.upstream = upstream
            d.now = clock.function
            d.telegram = telegram
            return d
        }

        static func message(_ id: Int64, chat: Int64, _ text: String, type: String = "private") -> TelegramUpdate {
            TelegramUpdate(updateId: id, message: TelegramMessage(
                messageId: id, chat: TelegramChat(id: chat, type: type, title: nil),
                from: TelegramUser(id: chat, isBot: false, languageCode: "en"), text: text))
        }

        func bot(_ app: Application, allowed: Set<Int64> = []) -> TelegramBot {
            TelegramBot(api: telegram, database: app.db, allowedChatIDs: allowed, now: clock.function,
                        logger: Logger(label: "test"))
        }

        func notifier(_ app: Application, allowed: Set<Int64> = []) -> TelegramNotifier {
            TelegramNotifier(api: telegram, database: app.db, allowedChatIDs: allowed, now: clock.function,
                             logger: Logger(label: "test"), perChatGap: .zero, globalGap: .zero)
        }

        /// The METAR feed with the given rows (raw, station, time).
        func ingestMetars(_ app: Application, _ rows: [(String, String, String)]) async throws {
            upstream.serve("metars.cache.csv.gz", TestGzip.compress(try FeedTests.metarCSV(rows)))
            #expect(await FeedTests.run(MetarFeed(), app) == 0)
        }

        @Test func `Commands: watch, list, wx, unwatch; the offset survives`() async throws {
            try await withTestApp(config: try TestEnvironment.config(["TELEGRAM_BOT_TOKEN": "test"]),
                                  dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                #expect(app.hub.telegram != nil && app.hub.ops == nil)
                try await ingestMetars(app, [("NFFN 010700Z 31008KT 9999 SCT028 BKN048 29/23 Q1012 NOSIG", "NFFN",
                                              "2026-12-01T07:00:00.000Z")])
                for (i, text) in ["/watch nffn", "/watch NWWW metar", "/list", "/wx NFFN", "/unwatch NWWW", "/list",
                                  "/watch@test_bot TOOLONG", "/start", "hello"].enumerated() {
                    telegram.queue(Self.message(Int64(100 + i), chat: 42, text))
                }
                try await bot(app).pollOnce(timeout: 0)
                let replies = telegram.messages.map(\.html)
                #expect(replies.count == 8)
                #expect(replies[0] == "Watching NFFN (metar, taf).")
                #expect(replies[1] == "Watching NWWW (metar).")
                #expect(replies[2] == "NFFN (metar,taf)\nNWWW (metar)")
                #expect(replies[3].hasPrefix("<b>NFFN METAR 010700Z</b>\nSCT028 BKN048 · 310/8KT"))
                #expect(replies[3].hasSuffix("<pre>NFFN 010700Z 31008KT 9999 SCT028 BKN048 29/23 Q1012 NOSIG</pre>"))
                #expect(replies[4] == "No longer watching NWWW.")
                #expect(replies[5] == "NFFN (metar,taf)")
                #expect(replies[6].hasPrefix("Usage: /watch"))
                #expect(replies[7].contains("/wx NFFN"))
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM telegram_chat") == 1)

                // The next poll starts after the last update: nothing is answered twice.
                try await bot(app).pollOnce(timeout: 0)
                #expect(telegram.messages.count == 8)
                #expect(telegram.offsets.last == 109)
            }
        }

        @Test func `The allow-list, removal from a chat and a group migration`() async throws {
            try await withTestApp(config: try TestEnvironment.config(["TELEGRAM_BOT_TOKEN": "test"]),
                                  dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                telegram.queue(Self.message(1, chat: 7, "/watch NFFN"))
                telegram.queue(Self.message(2, chat: -5, "/watch NZAA", type: "group"))
                try await bot(app, allowed: [-5]).pollOnce(timeout: 0)
                #expect(telegram.messages.map(\.chat) == [7, -5])
                #expect(telegram.messages[0].html == "This bot is private. Chat id: 7")
                #expect(try await TestDatabase.count(app, "SELECT COUNT(*) AS n FROM telegram_watch") == 1)

                telegram.queue(TelegramUpdate(updateId: 3, message: TelegramMessage(
                    messageId: 3, chat: TelegramChat(id: -5, type: "group"), migrateToChatId: -1005)))
                telegram.queue(TelegramUpdate(updateId: 4, myChatMember: TelegramChatMemberUpdated(
                    chat: TelegramChat(id: -1005, type: "supergroup", title: "Crew"),
                    newChatMember: TelegramChatMember(status: "kicked"))))
                try await bot(app, allowed: [-5]).pollOnce(timeout: 0)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM telegram_watch WHERE chat_id = -1005 AND icao = 'NZAA'
                    """) == 1)
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM telegram_chat WHERE chat_id = -1005 AND blocked_at IS NOT NULL
                    """) == 1)
            }
        }

        @Test func `The notifier sends new reports of watched stations once, merged per chat`() async throws {
            try await withTestApp(config: try TestEnvironment.config(["TELEGRAM_BOT_TOKEN": "test"]),
                                  dependencies: dependencies) { app in
                try await TestDatabase.reset(app)
                try await ingestMetars(app, [("NFFN 010600Z 31008KT 9999 FEW020 28/23 Q1012", "NFFN",
                                              "2026-12-01T06:00:00.000Z")])
                for (i, text) in ["/watch NFFN", "/watch NWWW metar"].enumerated() {
                    telegram.queue(Self.message(Int64(i + 1), chat: 42, text))
                }
                telegram.queue(Self.message(3, chat: 43, "/watch NFFN taf"))
                telegram.queue(Self.message(4, chat: 44, "/watch NFFN"))
                try await bot(app).pollOnce(timeout: 0)
                let afterCommands = telegram.messages.count

                // First pass: position at the current change number, no backlog.
                #expect(try await notifier(app).runOnce() == 0)
                try await ingestMetars(app, [
                    ("NFFN 010700Z 31010KT 9999 SCT028 29/23 Q1011", "NFFN", "2026-12-01T07:00:00.000Z"),
                    ("NWWW 010700Z 14017KT 9999 FEW038 25/22 Q1014", "NWWW", "2026-12-01T07:00:00.000Z"),
                    ("NZAA 010700Z 22020KT 9999 FEW050 18/09 Q1021", "NZAA", "2026-12-01T07:00:00.000Z"),
                ])
                telegram.failNext(44, .api(code: 403, description: "Forbidden: bot was blocked by the user",
                                           retryAfter: nil, migrateTo: nil))
                #expect(try await notifier(app).runOnce() == 1)
                let sent = Array(telegram.messages.dropFirst(afterCommands))
                #expect(sent.map(\.chat) == [42])
                #expect(sent[0].html.contains("NFFN METAR 010700Z") && sent[0].html.contains("NWWW METAR 010700Z"))
                #expect(!sent[0].html.contains("NZAA"))
                #expect(try await TestDatabase.count(app, """
                    SELECT COUNT(*) AS n FROM telegram_chat WHERE chat_id = 44 AND blocked_at IS NOT NULL
                    """) == 1)
                // Nothing new: nothing sent; a 429 is waited for and retried once.
                #expect(try await notifier(app).runOnce() == 0)
                try await ingestMetars(app, [("NFFN 010730Z 31010KT 9999 SCT028 29/23 Q1011", "NFFN",
                                              "2026-12-01T07:30:00.000Z")])
                telegram.failNext(42, .api(code: 429, description: "Too Many Requests", retryAfter: 0, migrateTo: nil))
                #expect(try await notifier(app).runOnce() == 1)
            }
        }

        @Test func `Without a token the module is off; ops alerts at the third failure and on recovery`() async throws {
            try await withTestApp(dependencies: dependencies) { app in
                #expect(app.hub.telegram == nil && app.hub.ops == nil)
            }
            try await withTestApp(config: try TestEnvironment.config(["TELEGRAM_BOT_TOKEN": "test",
                                                                       "TELEGRAM_OPS_CHAT_ID": "-77"]),
                                  dependencies: dependencies) { app in
                let ops = try #require(app.hub.ops)
                for (before, after) in [(0, 1), (1, 2), (2, 3), (3, 4), (4, 0), (0, 0)] {
                    await ops.feedRan("metar", failuresBefore: before, failuresAfter: after)
                }
                let texts = telegram.messages.map(\.html)
                #expect(telegram.messages.allSatisfy { $0.chat == -77 })
                #expect(texts.count == 2)
                #expect(texts[0].hasSuffix("feed metar failed 3 times in a row"))
                #expect(texts[1].hasSuffix("feed metar recovered after 4 failures"))
            }
        }
    }
}
