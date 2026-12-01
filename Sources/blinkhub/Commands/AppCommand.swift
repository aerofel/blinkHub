import Fluent
import Foundation
import Vapor

/// `blinkhub app add | list | disable` (plan §7.6): the apps whose installs may attest.
struct AppCommand: AsyncCommandGroup {
    var help: String { "Manage the apps allowed to register devices." }

    var commands: [String: any AnyAsyncCommand] {
        ["add": AppAddCommand(), "list": AppListCommand(), "disable": AppDisableCommand()]
    }
}

struct CommandFailure: Error, CustomStringConvertible {
    var description: String
}

struct AppAddCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "slug", help: "Short name, for example starlog") var slug: String?
        @Option(name: "team-id", help: "Apple Team ID (App ID prefix)") var teamID: String?
        @Option(name: "bundle-id", help: "Bundle identifier") var bundleID: String?
        @Flag(name: "allow-development", help: "Accept development-environment keys") var allowDevelopment: Bool
    }

    var help: String { "Register an app: --slug --team-id --bundle-id [--allow-development]" }

    func run(using context: CommandContext, signature: Signature) async throws {
        let app = try await AppAdmin.add(slug: signature.slug, teamID: signature.teamID, bundleID: signature.bundleID,
                                         allowDevelopment: signature.allowDevelopment, on: context.application.db,
                                         now: Date())
        context.console.print("app \(app.slug) added (id \(app.id!))")
    }
}

enum AppAdmin {
    /// Registers an app. Fails cleanly when the slug, or the team and bundle id pair, already exists.
    static func add(slug: String?, teamID: String?, bundleID: String?, allowDevelopment: Bool, on db: any Database,
                    now: Date) async throws -> AppModel {
        guard let slug, slug.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil else {
            throw CommandFailure(description: "--slug: 1 to 32 lower-case letters, digits or dashes")
        }
        guard let team = teamID, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw CommandFailure(description: "--team-id: 10 upper-case letters or digits")
        }
        guard let bundle = bundleID, bundle.range(of: "^[A-Za-z0-9.-]{1,155}$", options: .regularExpression) != nil
        else { throw CommandFailure(description: "--bundle-id: letters, digits, dots and dashes") }
        if try await AppModel.query(on: db).group(.or, { or in
            or.filter(\.$slug == slug).group(.and) { $0.filter(\.$teamID == team).filter(\.$bundleID == bundle) }
        }).first() != nil {
            throw CommandFailure(description: "an app with this slug or this team and bundle id already exists")
        }
        let app = AppModel()
        app.slug = slug
        app.teamID = team
        app.bundleID = bundle
        app.appIDSHA256 = Binary(AppAttestVerifier.appIDHash(teamID: team, bundleID: bundle))
        app.allowDevelopment = allowDevelopment
        app.apnsTopic = bundle
        app.enabled = true
        app.createdAt = now
        try await app.create(on: db)
        return app
    }
}

struct AppListCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String { "List the apps." }

    func run(using context: CommandContext, signature: Signature) async throws {
        for app in try await AppModel.query(on: context.application.db).sort(\.$slug).all() {
            let state = app.enabled ? "enabled" : "disabled"
            let env = app.allowDevelopment ? "production+development" : "production"
            context.console.print("\(app.slug)\t\(app.teamID).\(app.bundleID)\t\(env)\t\(state)")
        }
    }
}

struct AppDisableCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "slug") var slug: String
    }

    var help: String { "Disable an app: every request from its devices answers 401." }

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let app = try await AppModel.query(on: context.application.db).filter(\.$slug == signature.slug).first()
        else { throw CommandFailure(description: "no app \(signature.slug)") }
        app.enabled = false
        try await app.save(on: context.application.db)
        context.console.print("app \(app.slug) disabled")
    }
}
