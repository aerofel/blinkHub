import Foundation

/// Fetches one AWC cache file with a conditional request and inflates it.
enum AWCFile {
    static let maxCompressed = 32 << 20

    /// nil when the file has not changed since the stored validators.
    static func fetch(_ name: String, context: FeedContext)
        async throws -> (data: Data, compressedBytes: Int, status: Int, validators: Validators)? {
        let url = "\(context.services.config.awcBaseURL)/data/cache/\(name)"
        switch try await context.services.upstream.fetch(url, validators: context.validators, maxBytes: maxCompressed) {
        case .notModified:
            return nil
        case .body(let gz, let status, let validators):
            return (try Gunzip.inflate(gz), gz.count, status, validators)
        }
    }

    /// A short note on rejected records for the run row (never more than a few reasons).
    static func note(rejects: [(index: Int, reason: String)]) -> String? {
        guard !rejects.isEmpty else { return nil }
        let first = rejects.prefix(3).map { "#\($0.index) \($0.reason)" }.joined(separator: "; ")
        return "\(rejects.count) records rejected: \(first)"
    }
}
