import Crypto
import Foundation
import Vapor

/// Validators on JSON answers (plan §6.7, §6.8): a weak ETag from the SHA-256 of the body, `Blinkhub-Digest` over the
/// uncompressed body, `Cache-Control: private, no-cache`, and `304` for a matching `If-None-Match`. Apache's
/// compression filters may append `-gzip` or `-br` to the ETag the client saw; those suffixes are ignored.
struct ResponseValidatorsMiddleware: AsyncMiddleware {
    static let digestHeader = "Blinkhub-Digest"

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        guard request.method == .GET || request.method == .HEAD, response.status == .ok,
              response.headers.contentType == .json || response.headers.contentType?.subType == "json",
              let body = response.body.buffer
        else { return response }

        let hash = SHA256.hash(data: Data(buffer: body))
        let tag = Self.etag(for: hash)
        response.headers.replaceOrAdd(name: .eTag, value: tag)
        response.headers.replaceOrAdd(name: Self.digestHeader, value: "sha-256=:\(Data(hash).base64EncodedString()):")
        response.headers.replaceOrAdd(name: .cacheControl, value: "private, no-cache")

        if let candidates = request.headers.first(name: .ifNoneMatch), Self.matches(candidates, tag) {
            let notModified = Response(status: .notModified)
            for name in [HTTPHeaders.Name.eTag, .cacheControl] {
                if let v = response.headers.first(name: name) { notModified.headers.replaceOrAdd(name: name, value: v) }
            }
            return notModified
        }
        return response
    }

    /// `W/"<16 hex characters of the SHA-256>"`.
    static func etag(for hash: SHA256.Digest) -> String {
        let hex = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "W/\"\(hex)\""
    }

    /// Weak comparison against a list of entity tags (or `*`), ignoring Apache's `-gzip` / `-br` suffixes.
    static func matches(_ header: String, _ tag: String) -> Bool {
        let wanted = opaque(tag)
        for part in header.split(separator: ",") {
            let candidate = part.trimmingCharacters(in: .whitespaces)
            if candidate == "*" || opaque(candidate) == wanted { return true }
        }
        return false
    }

    static func opaque(_ tag: String) -> String {
        var t = tag.hasPrefix("W/") ? String(tag.dropFirst(2)) : tag
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        for suffix in ["-gzip", "-br"] where t.hasSuffix(suffix) {
            t = String(t.dropLast(suffix.count))
        }
        return t
    }
}
