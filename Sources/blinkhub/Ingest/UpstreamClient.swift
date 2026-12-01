import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1

/// The validators of a fetched file, sent back as `If-None-Match` / `If-Modified-Since` on the next request.
struct Validators: Sendable, Equatable {
    var etag: String?
    var lastModified: Date?
}

/// The result of a conditional fetch.
enum UpstreamResult: Sendable, Equatable {
    case notModified
    case body(Data, status: Int, validators: Validators)
}

enum UpstreamError: Error, Equatable, CustomStringConvertible {
    case status(Int)
    case tooLarge(Int)

    var description: String {
        switch self {
        case .status(let code): "upstream answered HTTP \(code)"
        case .tooLarge(let limit): "upstream body larger than \(limit) bytes"
        }
    }

    var httpStatus: Int? {
        if case .status(let code) = self { code } else { nil }
    }
}

/// Outbound HTTP for the feeds (a protocol so that tests can replace it).
protocol Upstream: Sendable {
    func fetch(_ url: String, validators: Validators, maxBytes: Int) async throws -> UpstreamResult
}

/// The live client: one shared `HTTPClient`, the configured user agent, a 30 s timeout, conditional requests and a cap
/// on the body size.
struct HTTPUpstream: Upstream {
    let userAgent: String
    var client: HTTPClient = .shared
    var timeout: TimeAmount = .seconds(30)

    func fetch(_ url: String, validators: Validators, maxBytes: Int) async throws -> UpstreamResult {
        var request = HTTPClientRequest(url: url)
        request.headers.add(name: "User-Agent", value: userAgent)
        if let etag = validators.etag { request.headers.add(name: "If-None-Match", value: etag) }
        if let date = validators.lastModified {
            request.headers.add(name: "If-Modified-Since", value: HTTPDate.format(date))
        }
        let response = try await client.execute(request, timeout: timeout)
        switch response.status.code {
        case 304:
            return .notModified
        case 200 ..< 300:
            var body = try await response.body.collect(upTo: maxBytes)
            let data = body.readData(length: body.readableBytes) ?? Data()
            let found = Validators(etag: response.headers.first(name: "ETag"),
                                   lastModified: response.headers.first(name: "Last-Modified").flatMap(HTTPDate.parse))
            return .body(data, status: Int(response.status.code), validators: found)
        default:
            throw UpstreamError.status(Int(response.status.code))
        }
    }
}

/// IMF-fixdate (RFC 9110 §5.6.7), the only form servers must send: `Tue, 01 Dec 2026 07:14:07 GMT`.
enum HTTPDate {
    private static let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func format(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        return String(format: "%@, %02d %@ %04d %02d:%02d:%02d GMT", days[c.weekday! - 1], c.day!, months[c.month! - 1],
                      c.year!, c.hour!, c.minute!, c.second!)
    }

    static func parse(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 6, parts[5] == "GMT", let day = Int(parts[1]),
              let month = months.firstIndex(of: String(parts[2])), let year = Int(parts[3])
        else { return nil }
        let time = parts[4].split(separator: ":").compactMap { Int($0) }
        guard time.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month + 1, day: day, hour: time[0],
                                                  minute: time[1], second: time[2]))
    }
}
