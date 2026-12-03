import Fluent
import Foundation
import SQLKit
import Vapor

/// `blinkhub device create | list | revoke` (plan §7.5, §7.6).
struct DeviceCommand: AsyncCommandGroup {
    var help: String { "Manage devices and administrator-issued tokens." }

    var commands: [String: any AnyAsyncCommand] {
        ["create": DeviceCreateCommand(), "list": DeviceListCommand(), "revoke": DeviceRevokeCommand()]
    }
}

/// For the Simulator, Mac and `curl`: a device without an attested key and a token printed once.
struct DeviceCreateCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "app", help: "App slug") var app: String?
        @Option(name: "label", help: "Administrator note") var label: String?
        @Option(name: "platform", help: "ios (default) or macos") var platform: String?
    }

    var help: String { "Create a device and print its token once: --app <slug> --label <note> [--platform ios|macos]" }

    func run(using context: CommandContext, signature: Signature) async throws {
        let created = try await DeviceAdmin.create(appSlug: signature.app, label: signature.label,
                                                   platform: signature.platform, on: context.application.db,
                                                   now: Date())
        context.console.print("device \(created.deviceID.uuidString)")
        context.console.print("token  \(created.token)")
        context.console.print("The token is shown once and expires \(created.expiresAt.formatted(.iso8601)).")
    }
}

enum DeviceAdmin {
    /// A device without an attested key, and its first token (returned once; only its hash is stored).
    static func create(appSlug: String?, label: String?, platform: String?, on db: any Database, now: Date)
        async throws -> (deviceID: UUID, token: String, expiresAt: Date) {
        guard let appSlug, let app = try await AppModel.query(on: db).filter(\.$slug == appSlug).first() else {
            throw CommandFailure(description: "--app: an existing app slug")
        }
        let platform = platform ?? "ios"
        guard ["ios", "macos"].contains(platform) else { throw CommandFailure(description: "--platform: ios or macos") }
        let device = DeviceModel()
        device.id = UUID()
        device.appID = UInt16(app.id!)
        device.platform = platform
        device.label = label.map { String($0.prefix(80)) }
        device.createdAt = now
        device.updatedAt = now
        try await device.create(on: db)
        let issued = try await DeviceCredentials.issueToken(deviceID: device.id!, on: db, now: now)
        return (device.id!, issued.token, issued.expiresAt)
    }
}

struct DeviceListCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "app", help: "Only this app") var app: String?
    }

    var help: String { "List devices: id, app, platform, version, label, last seen, state." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let db = context.application.db
        let apps = Dictionary(uniqueKeysWithValues: try await AppModel.query(on: db).all().map { (UInt16($0.id!), $0.slug) })
        var query = DeviceModel.query(on: db).sort(\.$createdAt)
        if let slug = signature.app {
            guard let id = apps.first(where: { $0.value == slug })?.key else {
                throw CommandFailure(description: "no app \(slug)")
            }
            query = query.filter(\.$appID == id)
        }
        for d in try await query.all() {
            let seen = d.lastSeenAt.map { $0.formatted(.iso8601) } ?? "-"
            let state = d.revokedAt == nil ? (d.attestedKeyID == nil ? "admin" : "attested") : "revoked"
            context.console.print([d.id!.uuidString, apps[d.appID] ?? "?", d.platform, d.appVersion ?? "-",
                                   d.label ?? "-", seen, state].joined(separator: "\t"))
        }
    }
}

struct DeviceRevokeCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "deviceID") var deviceID: String
    }

    var help: String { "Revoke a device: its tokens and key stop working; the install must attest a new key." }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let id = UUID(uuidString: signature.deviceID) else {
            throw CommandFailure(description: "not a device id")
        }
        try await DeviceRevocation.revoke(id, on: context.application.db, now: Date())
        context.console.print("device \(id.uuidString) revoked")
    }
}

enum DeviceRevocation {
    static func revoke(_ id: UUID, on db: any Database, now: Date) async throws {
        try await db.transaction { tx in
            guard let device = try await DeviceModel.find(id, on: tx) else {
                throw CommandFailure(description: "no device \(id.uuidString)")
            }
            device.revokedAt = now
            device.updatedAt = now
            device.apnsToken = nil  // no pushes to a revoked install
            device.apnsEnvironment = nil
            device.apnsTokenAt = nil
            try await device.save(on: tx)
            try await DeviceTokenModel.query(on: tx).filter(\.$deviceID == id).filter(\.$revokedAt == nil)
                .set(\.$revokedAt, to: now).update()
            if let keyID = device.attestedKeyID {
                try await AttestedKeyModel.query(on: tx).filter(\.$id == keyID).set(\.$revokedAt, to: now).update()
            }
        }
    }
}
