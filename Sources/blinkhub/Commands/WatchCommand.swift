import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `blinkhub watch add | remove | list` (plan §3.3): the configured watch list of aerodromes and FIRs. It decides
/// what is reported and, later, pushed; it does not limit what is stored or served.
struct WatchCommand: AsyncCommandGroup {
    var help: String { "Manage the watch list of aerodromes and FIRs." }

    var commands: [String: any AnyAsyncCommand] {
        ["add": WatchAddCommand(), "remove": WatchRemoveCommand(), "list": WatchListCommand()]
    }
}

struct WatchAddCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "icao", help: "ICAO indicator") var icao: String
        @Flag(name: "fir", help: "The indicator is a FIR") var fir: Bool
        @Option(name: "note", help: "Administrator note") var note: String?
    }

    var help: String { "Add an aerodrome (or a FIR with --fir) to the watch list: <ICAO> [--fir] [--note <text>]" }

    func run(using context: CommandContext, signature: Signature) async throws {
        let entry = try await WatchList.add(signature.icao, fir: signature.fir, note: signature.note,
                                            on: context.application.db, now: Date())
        context.console.print("watching \(entry.kind) \(entry.icao)")
    }
}

struct WatchRemoveCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "icao", help: "ICAO indicator") var icao: String
        @Flag(name: "fir", help: "The indicator is a FIR") var fir: Bool
    }

    var help: String { "Remove an aerodrome (or a FIR with --fir) from the watch list." }

    func run(using context: CommandContext, signature: Signature) async throws {
        let entry = try WatchList.entry(signature.icao, fir: signature.fir)
        guard try await WatchList.remove(entry, on: context.application.db) else {
            throw CommandFailure(description: "\(entry.kind) \(entry.icao) is not watched")
        }
        context.console.print("no longer watching \(entry.kind) \(entry.icao)")
    }
}

struct WatchListCommand: AsyncCommand {
    struct Signature: CommandSignature {}

    var help: String { "List the watch list with the number of NOTAMs in effect for each entry." }

    func run(using context: CommandContext, signature: Signature) async throws {
        for row in try await WatchList.list(on: context.application.db, now: Date()) {
            context.console.print([row.kind, row.icao, String(row.activeNotams), row.note ?? "-"]
                .joined(separator: "\t"))
        }
    }
}

enum WatchList {
    struct Entry: Equatable {
        var kind: String
        var icao: String
    }

    struct Row: Equatable {
        var kind: String
        var icao: String
        var note: String?
        var activeNotams: Int
    }

    static func entry(_ icao: String, fir: Bool) throws -> Entry {
        let code = icao.uppercased()
        guard isICAO(code) else { throw CommandFailure(description: "not an ICAO indicator: \(icao.prefix(8))") }
        return Entry(kind: fir ? "fir" : "aerodrome", icao: code)
    }

    @discardableResult
    static func add(_ icao: String, fir: Bool, note: String?, on db: any Database, now: Date) async throws -> Entry {
        let e = try entry(icao, fir: fir)
        let sql = db as! any SQLDatabase
        try await sql.raw("""
            INSERT INTO watch_location (kind, icao, note, created_at)
            VALUES (\(bind: e.kind), \(bind: e.icao), \(bind: note.map { String($0.prefix(200)) }), \(bind: now))
            ON DUPLICATE KEY UPDATE note = COALESCE(VALUES(note), note)
            """).run()
        return e
    }

    static func remove(_ e: Entry, on db: any Database) async throws -> Bool {
        let sql = db as! any SQLDatabase
        let n = try await sql.raw("""
            SELECT COUNT(*) AS n FROM watch_location WHERE kind = \(bind: e.kind) AND icao = \(bind: e.icao)
            """).all().first?.decode(column: "n", as: Int.self) ?? 0
        try await sql.delete(from: "watch_location").where("kind", .equal, e.kind).where("icao", .equal, e.icao).run()
        return n > 0
    }

    /// The watch list; for each entry, the NOTAMs in effect that `GET /v1/notams` would serve for it.
    static func list(on db: any Database, now: Date) async throws -> [Row] {
        let sql = db as! any SQLDatabase
        let rows = try await sql.raw("SELECT kind, icao, note FROM watch_location ORDER BY kind, icao").all()
        var out: [Row] = []
        for row in rows {
            let kind = try row.decode(column: "kind", as: String.self)
            let icao = try row.decode(column: "icao", as: String.self)
            let count = try await NotamQuery.count(kind == "fir" ? NotamQuery.Scope(locations: [], firs: [icao])
                                                                 : NotamQuery.Scope(locations: [icao], firs: []),
                                                   on: sql, now: now)
            out.append(Row(kind: kind, icao: icao, note: try row.decode(column: "note", as: String?.self),
                           activeNotams: count))
        }
        return out
    }
}
