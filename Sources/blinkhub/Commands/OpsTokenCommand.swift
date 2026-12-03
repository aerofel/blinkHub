import Foundation
import Vapor

/// `blinkhub ops-token create | list | revoke`: service tokens of the operator API (`/ops/v1`).
struct OpsTokenCommand: AsyncCommandGroup {
    var help: String { "Manage service tokens of the operator API (/ops/v1)." }

    var commands: [String: any AnyAsyncCommand] {
        ["create": OpsTokenCreateCommand(), "list": OpsTokenListCommand(), "revoke": OpsTokenRevokeCommand()]
    }
}

struct OpsTokenCreateCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "name", help: "Consumer name (its watches belong to it); keep it across rotations") var name: String?
        @Option(name: "scopes", help: "read (default), watch, or read,watch") var scopes: String?
        @Option(name: "expires-days", help: "Days until expiry (default: none)") var expiresDays: Int?
        @Option(name: "note", help: "Administrator note") var note: String?
    }

    var help: String {
        "Create a service token and print it once: --name <consumer> [--scopes read,watch] [--expires-days N] [--note <text>]"
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let created = try await ServiceTokenAdmin.create(name: signature.name, scopes: signature.scopes,
                                                         expiresInDays: signature.expiresDays, note: signature.note,
                                                         on: context.application.db, now: Date())
        context.console.print("id     \(created.id.uuidString)")
        context.console.print("scopes \(created.scopes)")
        context.console.print("token  \(created.token)")
        context.console.print("The token is shown once" + (created.expiresAt.map { " and expires \($0.formatted(.iso8601))" } ?? "")
            + ". Only its SHA-256 is stored.")
    }
}

struct OpsTokenListCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String { "List service tokens: id, name, scopes, created, expires, last used, state, note (never tokens)." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let now = Date()
        for t in try await ServiceTokenAdmin.list(on: context.application.db) {
            context.console.print([t.id.uuidString, t.name, t.scopes, t.createdAt.formatted(.iso8601),
                                   t.expiresAt.map { $0.formatted(.iso8601) } ?? "-",
                                   t.lastUsedAt.map { $0.formatted(.iso8601) } ?? "-", t.state(at: now),
                                   t.note ?? "-"].joined(separator: "\t"))
        }
    }
}

struct OpsTokenRevokeCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "tokenID") var tokenID: String
    }

    var help: String { "Revoke a service token by id; the consumer's watches stay." }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let id = UUID(uuidString: signature.tokenID) else { throw CommandFailure(description: "not a token id") }
        try await ServiceTokenAdmin.revoke(id, on: context.application.db, now: Date())
        context.console.print("service token \(id.uuidString) revoked")
    }
}
