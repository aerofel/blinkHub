import Foundation

/// The `Range` header of a bundle download (RFC 9110 §14), for resuming an interrupted transfer. Only one byte range
/// is served; a list of several ranges gets the whole body, which a client must accept.
public enum ByteRange: Equatable, Sendable {
    /// Serve the whole body (`200`): no header, a header of another unit, several ranges, or a malformed one.
    case whole
    /// Serve `start ... end` (inclusive) of the body (`206`).
    case partial(start: Int, end: Int)
    /// No byte of the range exists (`416`).
    case unsatisfiable

    /// Resolves `header` against a body of `length` bytes.
    public static func resolve(_ header: String?, length: Int) -> ByteRange {
        guard let header else { return .whole }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .whole }
        let spec = trimmed.dropFirst("bytes=".count).trimmingCharacters(in: .whitespaces)
        guard !spec.contains(","), let dash = spec.firstIndex(of: "-") else { return .whole }
        let first = spec[..<dash].trimmingCharacters(in: .whitespaces)
        let last = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        guard first.allSatisfy(\.isASCIIDigit), last.allSatisfy(\.isASCIIDigit) else { return .whole }
        switch (Int(first), Int(last)) {
        case (nil, let suffix?):  // bytes=-n: the last n bytes
            guard first.isEmpty else { return .whole }
            guard suffix > 0, length > 0 else { return .unsatisfiable }
            return .partial(start: max(0, length - suffix), end: length - 1)
        case (let start?, nil):  // bytes=a-
            guard last.isEmpty else { return .whole }
            return start < length ? .partial(start: start, end: length - 1) : .unsatisfiable
        case (let start?, let end?):  // bytes=a-b
            guard start <= end else { return .whole }
            return start < length ? .partial(start: start, end: min(end, length - 1)) : .unsatisfiable
        default:
            return .whole
        }
    }

    /// `If-Range`: the range applies only when the client's validator is the current strong entity tag. A date or
    /// another tag means the client's partial copy is of something else: send the whole body.
    public static func ifRangeAllows(_ ifRange: String?, etag: String) -> Bool {
        guard let ifRange = ifRange?.trimmingCharacters(in: .whitespaces) else { return true }
        return ifRange == etag
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
