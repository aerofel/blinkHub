import Foundation
import NIOCore
import NIOHTTP1

// A thin client of the Telegram Bot API (current version 10.4) for the few methods the module uses (plan §9.1,
// §17 task 12). The Bot API keeps existing methods working and unknown fields are ignored, so field names of today
// are all "being on 10.4" takes.

struct TelegramUser: Codable, Sendable, Equatable {
    var id: Int64
    var isBot: Bool
    var username: String?
    var languageCode: String?
}

struct TelegramChat: Codable, Sendable, Equatable {
    var id: Int64
    /// `private`, `group`, `supergroup` or `channel`.
    var type: String
    var title: String?
}

struct TelegramMessage: Codable, Sendable, Equatable {
    var messageId: Int64
    var chat: TelegramChat
    var from: TelegramUser?
    var text: String?
    /// Set on the service message of a group that became a supergroup.
    var migrateToChatId: Int64?
}

struct TelegramChatMember: Codable, Sendable, Equatable {
    /// `creator`, `administrator`, `member`, `restricted`, `left` or `kicked`.
    var status: String
}

struct TelegramChatMemberUpdated: Codable, Sendable, Equatable {
    var chat: TelegramChat
    var newChatMember: TelegramChatMember
}

struct TelegramUpdate: Codable, Sendable, Equatable {
    var updateId: Int64
    var message: TelegramMessage?
    var myChatMember: TelegramChatMemberUpdated?
}

struct TelegramBotCommand: Codable, Sendable, Equatable {
    var command: String
    var description: String
}

/// A Bot API error (`ok: false`) or a transport failure. Never carries the token or the request URL.
enum TelegramError: Error, Equatable, CustomStringConvertible {
    case api(code: Int, description: String, retryAfter: Int?, migrateTo: Int64?)
    case transport(String)
    case malformedResponse(String)

    var description: String {
        switch self {
        case .api(let code, let text, _, _): "Telegram error \(code): \(text)"
        case .transport(let kind): "Telegram transport error (\(kind))"
        case .malformedResponse(let method): "Telegram answered \(method) with an unreadable body"
        }
    }
}

/// The methods the module calls (a protocol so that tests can replace it, and a library could later).
protocol TelegramAPI: Sendable {
    func getMe() async throws -> TelegramUser
    func deleteWebhook() async throws
    func getUpdates(offset: Int64?, timeout: Int, allowedUpdates: [String]) async throws -> [TelegramUpdate]
    /// HTML parse mode, link previews off.
    func sendMessage(chatID: Int64, html: String) async throws
    func setMyCommands(_ commands: [TelegramBotCommand]) async throws
}

/// The live client: JSON `POST https://api.telegram.org/bot<token>/<method>` over the request/response transport.
struct TelegramBotClient: TelegramAPI {
    static let baseURL = "https://api.telegram.org"

    let token: String
    let transport: any HTTPTransport

    func getMe() async throws -> TelegramUser {
        try await call("getMe", [String: String]())
    }

    func deleteWebhook() async throws {
        let _: Bool = try await call("deleteWebhook", ["drop_pending_updates": false])
    }

    func getUpdates(offset: Int64?, timeout: Int, allowedUpdates: [String]) async throws -> [TelegramUpdate] {
        struct Body: Encodable {
            var offset: Int64?
            var timeout: Int
            var allowedUpdates: [String]
        }
        return try await call("getUpdates", Body(offset: offset, timeout: timeout, allowedUpdates: allowedUpdates),
                              timeout: timeout + 15)
    }

    func sendMessage(chatID: Int64, html: String) async throws {
        struct Body: Encodable {
            struct Preview: Encodable { var isDisabled = true }
            var chatId: Int64
            var text: String
            var parseMode = "HTML"
            var linkPreviewOptions = Preview()
        }
        let _: TelegramMessage = try await call("sendMessage", Body(chatId: chatID, text: html))
    }

    func setMyCommands(_ commands: [TelegramBotCommand]) async throws {
        let _: Bool = try await call("setMyCommands", ["commands": commands])
    }

    // MARK: - Transport

    private struct Envelope<T: Decodable>: Decodable {
        struct Parameters: Decodable {
            var retryAfter: Int?
            var migrateToChatId: Int64?
        }

        var ok: Bool
        var result: T?
        var errorCode: Int?
        var description: String?
        var parameters: Parameters?
    }

    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private func call<Body: Encodable, Result: Decodable>(_ method: String, _ body: Body, timeout: Int = 30)
        async throws -> Result {
        let request = OutboundRequest(
            method: .POST, url: "\(Self.baseURL)/bot\(token)/\(method)",
            headers: [("Content-Type", "application/json")], body: try Self.encoder().encode(body),
            maxBytes: 4 << 20, timeout: .seconds(Int64(timeout)))
        let response: OutboundResponse
        do {
            response = try await transport.send(request)
        } catch let error as CancellationError {
            throw error
        } catch {
            // The error of the HTTP client may name the URL, which holds the token: keep only its type.
            throw TelegramError.transport(String(describing: type(of: error)))
        }
        guard let envelope = try? Self.decoder().decode(Envelope<Result>.self, from: response.body) else {
            throw TelegramError.malformedResponse(method)
        }
        guard envelope.ok, let result = envelope.result else {
            throw TelegramError.api(code: envelope.errorCode ?? response.status,
                                    description: String((envelope.description ?? "no description").prefix(200)),
                                    retryAfter: envelope.parameters?.retryAfter,
                                    migrateTo: envelope.parameters?.migrateToChatId)
        }
        return result
    }
}

/// HTML for Telegram's `parse_mode: HTML`: only `&`, `<` and `>` need escaping.
enum TelegramHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
