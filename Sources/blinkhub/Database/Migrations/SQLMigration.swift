import Fluent
import Foundation
import SQLKit
import Vapor

/// A migration that runs reviewed SQL through SQLKit (plan §5.3), so the production schema is exactly the DDL of the
/// plan. Every statement is repeatable (`IF NOT EXISTS`, `INSERT IGNORE`): MariaDB schema changes are not
/// transactional, and a migration that stopped half-way must be safe to run again.
protocol SQLMigration: AsyncMigration {
    var statements: [SQLQueryString] { get }
    /// Tables dropped on revert, in this order.
    var tables: [String] { get }
}

extension SQLMigration {
    func prepare(on database: any Database) async throws {
        let sql = database as! any SQLDatabase
        for statement in statements {
            try await sql.raw(statement).run()
        }
    }

    func revert(on database: any Database) async throws {
        let sql = database as! any SQLDatabase
        for table in tables {
            try await sql.raw("DROP TABLE IF EXISTS \(ident: table)").run()
        }
    }
}

enum Migrations {
    static func register(on app: Application) {
        app.migrations.add(M001_Provenance())
        app.migrations.add(M002_Reference())
        app.migrations.add(M003_Product())
        app.migrations.add(M004_Weather())
        app.migrations.add(M005_Apps())
        app.migrations.add(M006_Notam())
        app.migrations.add(M007_Advisory())
        app.migrations.add(M008_Telegram())
        app.migrations.add(M009_Subscription())
        app.migrations.add(M010_SubscriptionOwner())
        app.migrations.add(M011_Push())
        // Operator API, numbered apart from the phase migrations.
        app.migrations.add(M020_ServiceToken())
        // Phase 7. New migrations go at the end of the list: an instance that already ran M020 runs only these.
        app.migrations.add(M012_Bundle())
    }
}

/// Ids of the `source` rows (seeded by M001).
enum SourceID {
    static let noaaAWC: UInt16 = 1
    static let noaaTG: UInt16 = 2
    static let faaNMS: UInt16 = 3
    static let blinkhub: UInt16 = 4

    /// The contract's `source.provider` for a source row.
    static func provider(_ id: UInt16) -> String {
        switch id {
        case noaaAWC: "noaa"
        case noaaTG: "noaa-tg"
        case faaNMS: "faa-nms"
        default: "blinkhub"
        }
    }
}
