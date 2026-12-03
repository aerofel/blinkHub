import Foundation

/// `POST /v1/subscriptions/{id}/bundle` (plan §21): where to download the current snapshot as an immutable,
/// Brotli-compressed bundle, and how to check it.
public struct BundleResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var bundleID: String
    /// Relative to the API base: `bundles/<bundleID>`.
    public var path: String
    /// Bytes to download (compressed).
    public var size: Int
    /// Bytes of the snapshot JSON after decompression.
    public var plainSize: Int
    /// `sha-256=:<base64>:` of the snapshot JSON, as `Blinkhub-Digest`.
    public var digest: String
    public var lastSeq: UInt64
    public var asOf: Date
    public var expiresAt: Date

    public init(bundleID: String, size: Int, plainSize: Int, digest: String, lastSeq: UInt64, asOf: Date,
                expiresAt: Date) {
        self.schemaVersion = 1
        self.bundleID = bundleID
        self.path = "bundles/\(bundleID)"
        self.size = size
        self.plainSize = plainSize
        self.digest = digest
        self.lastSeq = lastSeq
        self.asOf = asOf
        self.expiresAt = expiresAt
    }
}
