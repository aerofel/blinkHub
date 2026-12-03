import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// `GET /ops/v1/notams/search`: NOTAMs in force matching the filters, newest stored first, in pages.
///
/// Filters (at least one of the first six): `locations`, `firs` (as `/notams`), `text` (1 to 5 words, at least 3
/// characters in all; every word must appear in the ICAO text), `qCode` (a Q-code or its start: `QMRLC`, `QMR`, `MR`),
/// `series` (one letter), `publishedSince`; `validAt` (in force at that time instead of now or later); `limit` (1–200,
/// default 50); `cursor` (from the previous page); `fields=summary|full` (summary cuts each text). Every query runs
/// with a 3 s statement timeout; duplicates are served once.
struct OpsNotamSearchController: RouteCollection {
    static let defaultLimit = 50
    static let maxLimit = 200
    static let maxWords = 5

    func boot(routes: any RoutesBuilder) throws {
        routes.get("notams", "search", use: search)
    }

    func search(req: Request) async throws -> OpsNotamSearchResponse {
        let q = try Self.parse(req)
        let now = req.hub.now()
        let sql = req.db as! any SQLDatabase
        let rows: [(id: UInt64, notam: Notam)]
        do {
            rows = try await sql.raw("""
                SET STATEMENT max_statement_time=3 FOR
                SELECT p.id AS pid, \(NotamQuery.columns) FROM product p JOIN notam n ON n.product_id = p.id
                WHERE \(Self.conditions(q, now: now))
                ORDER BY p.id DESC LIMIT \(bind: q.limit + 1)
                """).all().map { r in (try r.decode(column: "pid", as: UInt64.self), try NotamQuery.row(r).notam) }
        } catch let error where String(describing: error).contains("max_statement_time") {
            throw APIError(status: .serviceUnavailable, code: "unavailable",
                           message: "the search took too long: narrow it", headers: ["Retry-After": "5"])
        }
        let more = rows.count > q.limit
        let page = Array(rows.prefix(q.limit))
        var notams = NotamQuery.unique(page.map(\.notam))
        if q.summary {
            notams = notams.map { n in
                var cut = n
                if cut.raw.count > OpsNotamSearchResponse.summaryChars {
                    cut.raw = String(cut.raw.prefix(OpsNotamSearchResponse.summaryChars - 1)) + "…"
                }
                return cut
            }
        }
        let coverage = req.hub.nms != nil ? try await NotamController.coverage(on: req.db, now: now) : Coverage.none
        return OpsNotamSearchResponse(notams: notams, more: more,
                                      nextCursor: more ? page.last.map { "c1.\($0.id)" } : nil,
                                      fields: q.summary ? "summary" : "full", coverage: coverage)
    }

    struct Query: Sendable, Equatable {
        var locations: [String] = []
        var firs: [String] = []
        var words: [String] = []
        var qCode: String?
        var series: String?
        var publishedSince: Date?
        var validAt: Date?
        var limit = OpsNotamSearchController.defaultLimit
        var before: UInt64?
        var summary = true
    }

    static func parse(_ req: Request) throws -> Query {
        var q = Query()
        q.locations = try NotamController.parseList(req.query[String.self, at: "locations"], name: "locations")
        q.firs = try NotamController.parseList(req.query[String.self, at: "firs"], name: "firs")
        guard q.locations.count + q.firs.count <= MetaController.maxIDs else {
            throw APIError.badRequest("at most \(MetaController.maxIDs) locations and firs together")
        }
        if let text = req.query[String.self, at: "text"]?.trimmingCharacters(in: .whitespaces), !text.isEmpty {
            let words = text.uppercased().split(whereSeparator: \.isWhitespace).map(String.init)
            guard (1 ... maxWords).contains(words.count), words.joined().count >= 3, words.allSatisfy({ $0.count <= 40 })
            else { throw APIError.badRequest("text is 1 to \(maxWords) words, at least 3 characters") }
            q.words = words
        }
        if let code = req.query[String.self, at: "qCode"]?.uppercased(), !code.isEmpty {
            let full = code.hasPrefix("Q") ? code : "Q" + code
            guard (2 ... 5).contains(full.count), full.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                throw APIError.badRequest("qCode is a Q-code or its start, e.g. QMRLC, QMR or MR")
            }
            q.qCode = full
        }
        if let series = req.query[String.self, at: "series"]?.uppercased(), !series.isEmpty {
            guard series.count == 1, series.first!.isASCII, series.first!.isLetter else {
                throw APIError.badRequest("series is one letter")
            }
            q.series = series
        }
        q.publishedSince = try time(req, "publishedSince")
        q.validAt = try time(req, "validAt")
        if let limit = req.query[String.self, at: "limit"] {
            guard let n = Int(limit), (1 ... maxLimit).contains(n) else {
                throw APIError.badRequest("limit is between 1 and \(maxLimit)")
            }
            q.limit = n
        }
        if let cursor = req.query[String.self, at: "cursor"], !cursor.isEmpty {
            guard cursor.hasPrefix("c1."), let id = UInt64(cursor.dropFirst(3)) else {
                throw APIError.badRequest("cursor is not valid")
            }
            q.before = id
        }
        switch req.query[String.self, at: "fields"] ?? "summary" {
        case "summary": q.summary = true
        case "full": q.summary = false
        default: throw APIError.badRequest("fields is summary or full")
        }
        guard !q.locations.isEmpty || !q.firs.isEmpty || !q.words.isEmpty || q.qCode != nil || q.series != nil
            || q.publishedSince != nil
        else {
            throw APIError.badRequest("give at least one of locations, firs, text, qCode, series, publishedSince")
        }
        return q
    }

    static func time(_ req: Request, _ name: String) throws -> Date? {
        guard let text = req.query[String.self, at: name], !text.isEmpty else { return nil }
        guard let date = ISOTime.parse(text) else { throw APIError.badRequest("\(name) is an ISO 8601 time") }
        return date
    }

    /// `\`, `%` and `_` taken literally in a `LIKE` pattern (the default escape character is `\`).
    static func likeLiteral(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func conditions(_ q: Query, now: Date) -> SQLQueryString {
        let at = q.validAt ?? now
        var clause: SQLQueryString = "p.kind = 'notam' AND p.status = 'active' AND n.type <> 'C' AND \(NotamQuery.inForce(at))"
        if q.validAt != nil { clause = clause + " AND n.valid_from <= \(bind: at)" }
        if !q.locations.isEmpty || !q.firs.isEmpty {
            clause = clause + " AND " + NotamQuery.matches(NotamQuery.Scope(locations: q.locations, firs: q.firs))
        }
        for word in q.words { clause = clause + " AND p.raw LIKE \(bind: "%" + likeLiteral(word) + "%")" }
        if let code = q.qCode { clause = clause + " AND n.q_code LIKE \(bind: code + "%")" }
        if let series = q.series { clause = clause + " AND n.series = \(bind: series)" }
        if let since = q.publishedSince { clause = clause + " AND n.published_at >= \(bind: since)" }
        if let before = q.before { clause = clause + " AND p.id < \(bind: before)" }
        return clause
    }
}

extension OpsNotamSearchResponse: Content {}
