import Foundation
import NIOCore
import Testing

@testable import blinkhub

/// The Bot API client against a recorded transport: request shape (Bot API 10.4 field names), answers, errors.
struct TelegramClientTests {
    /// Answers every request with the next queued response and records the requests.
    final class RecordingTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var queue: [Result<OutboundResponse, any Error>] = []
        private(set) var requests: [OutboundRequest] = []

        func answer(_ json: String, status: Int = 200) {
            lock.withLock { queue.append(.success(OutboundResponse(status: status, headers: [], body: Data(json.utf8)))) }
        }

        func fail(_ error: any Error) {
            lock.withLock { queue.append(.failure(error)) }
        }

        func send(_ request: OutboundRequest) async throws -> OutboundResponse {
            try lock.withLock {
                requests.append(request)
                return try queue.removeFirst().get()
            }
        }

        func body(_ i: Int) throws -> [String: Any] {
            let data = lock.withLock { requests[i].body } ?? Data()
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
    }

    struct ConnectFailed: Error, CustomStringConvertible {
        var description: String { "connect to https://api.telegram.org/bot123:SECRET/getMe failed" }
    }

    let transport = RecordingTransport()
    var client: TelegramBotClient { TelegramBotClient(token: "123:SECRET", transport: transport) }

    @Test func `sendMessage posts HTML with link previews off`() async throws {
        transport.answer(#"{"ok":true,"result":{"message_id":7,"chat":{"id":-100,"type":"group"}}}"#)
        try await client.sendMessage(chatID: -100, html: "<b>NFFN</b>")
        let request = try #require(transport.requests.first)
        #expect(request.method == .POST)
        #expect(request.url == "https://api.telegram.org/bot123:SECRET/sendMessage")
        let body = try transport.body(0)
        #expect(body["chat_id"] as? Int == -100)
        #expect(body["text"] as? String == "<b>NFFN</b>")
        #expect(body["parse_mode"] as? String == "HTML")
        #expect((body["link_preview_options"] as? [String: Any])?["is_disabled"] as? Bool == true)
    }

    @Test func `getUpdates sends offset, timeout and allowed updates and decodes messages and member changes`()
        async throws {
        transport.answer("""
            {"ok":true,"result":[
              {"update_id":10,"message":{"message_id":1,"date":1796180000,"chat":{"id":42,"type":"private",
               "first_name":"P"},"from":{"id":42,"is_bot":false,"first_name":"P","language_code":"fr"},
               "text":"/watch nffn"}},
              {"update_id":11,"my_chat_member":{"chat":{"id":-5,"type":"group","title":"Crew"},
               "from":{"id":42,"is_bot":false,"first_name":"P"},"date":1796180001,
               "old_chat_member":{"status":"member","user":{"id":9,"is_bot":true,"first_name":"B"}},
               "new_chat_member":{"status":"kicked","user":{"id":9,"is_bot":true,"first_name":"B"},"until_date":0}}},
              {"update_id":12,"message":{"message_id":2,"chat":{"id":-5,"type":"group"},"migrate_to_chat_id":-1005}}
            ]}
            """)
        let updates = try await client.getUpdates(offset: 10, timeout: 50, allowedUpdates: ["message", "my_chat_member"])
        #expect(updates.map(\.updateId) == [10, 11, 12])
        #expect(updates[0].message?.text == "/watch nffn")
        #expect(updates[0].message?.from?.languageCode == "fr")
        #expect(updates[1].myChatMember?.newChatMember.status == "kicked")
        #expect(updates[1].myChatMember?.chat.title == "Crew")
        #expect(updates[2].message?.migrateToChatId == -1005)
        let body = try transport.body(0)
        #expect(body["offset"] as? Int == 10)
        #expect(body["timeout"] as? Int == 50)
        #expect(body["allowed_updates"] as? [String] == ["message", "my_chat_member"])
        #expect(transport.requests[0].timeout == .seconds(65))
    }

    @Test func `Errors keep code, retry_after and migrate_to_chat_id`() async throws {
        transport.answer(#"{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 7","parameters":{"retry_after":7}}"#,
                         status: 429)
        await #expect(throws: TelegramError.api(code: 429, description: "Too Many Requests: retry after 7",
                                                 retryAfter: 7, migrateTo: nil)) {
            try await client.sendMessage(chatID: 1, html: "x")
        }
        transport.answer(#"{"ok":false,"error_code":400,"description":"Bad Request: group chat was upgraded to a supergroup chat","parameters":{"migrate_to_chat_id":-1009}}"#,
                         status: 400)
        let error = await #expect(throws: TelegramError.self) { try await client.sendMessage(chatID: -9, html: "x") }
        guard case .api(400, _, nil, -1009)? = error else {
            Issue.record("unexpected \(String(describing: error))")
            return
        }
    }

    @Test func `A transport error never carries the token`() async throws {
        transport.fail(ConnectFailed())
        let error = await #expect(throws: TelegramError.self) { _ = try await client.getMe() }
        #expect(!String(describing: error).contains("SECRET"))
        transport.answer("<html>bad gateway</html>", status: 502)
        await #expect(throws: TelegramError.malformedResponse("getMe")) { _ = try await client.getMe() }
    }

    @Test func `setMyCommands, deleteWebhook and getMe`() async throws {
        transport.answer(#"{"ok":true,"result":true}"#)
        try await client.setMyCommands(TelegramBot.commands)
        let commands = try #require(try transport.body(0)["commands"] as? [[String: String]])
        #expect(commands.map { $0["command"] } == ["watch", "unwatch", "list", "wx", "help"])
        transport.answer(#"{"ok":true,"result":true}"#)
        try await client.deleteWebhook()
        #expect(try transport.body(1)["drop_pending_updates"] as? Bool == false)
        transport.answer(#"{"ok":true,"result":{"id":9,"is_bot":true,"first_name":"B","username":"blinkhub_test_bot"}}"#)
        #expect(try await client.getMe().username == "blinkhub_test_bot")
    }

    @Test func `HTML escaping`() {
        #expect(TelegramHTML.escape("TAF <AMD> & COR") == "TAF &lt;AMD&gt; &amp; COR")
    }
}
