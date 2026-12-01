import Foundation

/// The contract's error shape (contract §2): `{ "schemaVersion": 1, "error": { "code": "…", "message": "…" } }`.
public struct ErrorBody: Codable, Sendable, Equatable {
    public struct Detail: Codable, Sendable, Equatable {
        public var code: String
        public var message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public var schemaVersion: Int
    public var error: Detail

    public init(code: String, message: String) {
        self.schemaVersion = 1
        self.error = Detail(code: code, message: message)
    }
}
