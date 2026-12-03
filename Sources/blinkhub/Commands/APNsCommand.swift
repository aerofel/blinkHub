import Fluent
import Foundation
import SQLKit
import Vapor

/// `blinkhub apns add-key | list | disable | app` (plan §7.7, §20 task 9). Keys are metadata rows; the `.p8` file is
/// given to the service by systemd (`LoadCredential=apns-<TEAMID>-<KEYID>:/etc/blinkhub/apns/<TEAMID>-<KEYID>.p8`) and
/// read from `$CREDENTIALS_DIRECTORY` after a restart.
struct APNsCommand: AsyncCommandGroup {
    var help: String { "Manage APNs signing keys and which key and topic each app uses." }

    var commands: [String: any AnyAsyncCommand] {
        ["add-key": APNsAddKeyCommand(), "list": APNsListCommand(), "disable": APNsDisableCommand(),
         "app": APNsAppCommand()]
    }
}

enum APNsAdmin {
    /// Registers a key; the credential name defaults to `apns-<TEAMID>-<KEYID>`.
    static func addKey(teamID: String?, keyID: String?, credential: String?, on db: any Database, now: Date)
        async throws -> (id: UInt16, credential: String) {
        guard let team = teamID, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw CommandFailure(description: "--team-id: 10 upper-case letters or digits")
        }
        guard let key = keyID, key.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw CommandFailure(description: "--key-id: 10 upper-case letters or digits")
        }
        let name = credential ?? "apns-\(team)-\(key)"
        guard name.range(of: "^[A-Za-z0-9_.-]{1,64}$", options: .regularExpression) != nil, !name.hasPrefix(".") else {
            throw CommandFailure(description: "--credential: 1 to 64 letters, digits, '.', '-' or '_'")
        }
        let sql = db as! any SQLDatabase
        try await sql.raw("""
            INSERT INTO apns_key (team_id, key_id, credential_name, enabled, created_at)
            VALUES (\(bind: team), \(bind: key), \(bind: name), 1, \(bind: now))
            ON DUPLICATE KEY UPDATE credential_name = VALUES(credential_name), enabled = 1
            """).run()
        let id = try await sql.raw("SELECT id FROM apns_key WHERE team_id = \(bind: team) AND key_id = \(bind: key)")
            .all().first?.decode(column: "id", as: UInt16.self)
        return (id ?? 0, name)
    }

    /// Points an app at a key (by key id) and sets its topic (default: the bundle id). The key's team must be the
    /// app's team: a key signs for its own team's apps only.
    static func setApp(slug: String, keyID: String, topic: String?, on db: any Database) async throws -> String {
        guard let app = try await AppModel.query(on: db).filter(\.$slug == slug).first() else {
            throw CommandFailure(description: "no app \(slug)")
        }
        let sql = db as! any SQLDatabase
        guard let row = try await sql.raw("""
            SELECT id, team_id FROM apns_key WHERE key_id = \(bind: keyID) AND enabled = 1
            """).all().first
        else { throw CommandFailure(description: "no enabled key \(keyID)") }
        guard try row.decode(column: "team_id", as: String.self) == app.teamID else {
            throw CommandFailure(description: "key \(keyID) belongs to another team than app \(slug)")
        }
        let chosen = topic ?? app.bundleID
        guard chosen.range(of: "^[A-Za-z0-9.-]{1,155}$", options: .regularExpression) != nil else {
            throw CommandFailure(description: "--topic: letters, digits, dots and dashes")
        }
        app.apnsKeyID = try row.decode(column: "id", as: UInt16.self)
        app.apnsTopic = chosen
        try await app.save(on: db)
        return chosen
    }
}

struct APNsAddKeyCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "team-id", help: "Apple Team ID of the key") var teamID: String?
        @Option(name: "key-id", help: "Key ID of the .p8 key") var keyID: String?
        @Option(name: "credential", help: "Credential name (default apns-<TEAMID>-<KEYID>)") var credential: String?
    }

    var help: String { "Register an APNs key: --team-id --key-id [--credential <name>]" }

    func run(using context: CommandContext, signature: Signature) async throws {
        let added = try await APNsAdmin.addKey(teamID: signature.teamID, keyID: signature.keyID,
                                               credential: signature.credential, on: context.application.db,
                                               now: Date())
        context.console.print("key added (id \(added.id)); the service reads it from $CREDENTIALS_DIRECTORY/\(added.credential)")
    }
}

struct APNsListCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String { "List APNs keys and the apps using them." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let sql = context.application.db as! any SQLDatabase
        for r in try await sql.raw("""
            SELECT k.id, k.team_id, k.key_id, k.credential_name, k.enabled,
                   (SELECT GROUP_CONCAT(a.slug ORDER BY a.slug) FROM app a WHERE a.apns_key_id = k.id) AS apps
            FROM apns_key k ORDER BY k.id
            """).all() {
            context.console.print([
                try r.decode(column: "key_id", as: String.self), try r.decode(column: "team_id", as: String.self),
                try r.decode(column: "credential_name", as: String.self),
                try r.decode(column: "enabled", as: Bool.self) ? "enabled" : "disabled",
                try r.decode(column: "apps", as: String?.self) ?? "-",
            ].joined(separator: "\t"))
        }
    }
}

struct APNsDisableCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "keyID") var keyID: String
    }

    var help: String { "Disable an APNs key (takes effect at the next restart)." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let sql = context.application.db as! any SQLDatabase
        try await sql.raw("UPDATE apns_key SET enabled = 0 WHERE key_id = \(bind: signature.keyID)").run()
        context.console.print("key \(signature.keyID) disabled")
    }
}

struct APNsAppCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "slug") var slug: String
        @Option(name: "key", help: "Key ID") var key: String?
        @Option(name: "topic", help: "APNs topic (default: the bundle id)") var topic: String?
    }

    var help: String { "Push for an app: apns app <slug> --key <KEYID> [--topic <topic>]" }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let key = signature.key else { throw CommandFailure(description: "--key: a key id") }
        let topic = try await APNsAdmin.setApp(slug: signature.slug, keyID: key, topic: signature.topic,
                                               on: context.application.db)
        context.console.print("app \(signature.slug) pushes with key \(key), topic \(topic)")
    }
}
