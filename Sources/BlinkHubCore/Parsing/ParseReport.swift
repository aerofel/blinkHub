/// The outcome of parsing one upstream file: the records that parsed and, for every one that did not, why. A bad
/// record never aborts the file.
public struct ParseReport<Record: Sendable>: Sendable {
    public struct Reject: Sendable, Equatable {
        /// 1-based record number in the file (data rows only).
        public var index: Int
        public var reason: String

        public init(index: Int, reason: String) {
            self.index = index
            self.reason = reason
        }
    }

    public var records: [Record] = []
    public var rejects: [Reject] = []

    public init(records: [Record] = [], rejects: [Reject] = []) {
        self.records = records
        self.rejects = rejects
    }
}

/// Errors that stop a whole file (not a single record).
public enum ParseError: Error, Equatable, Sendable {
    case notUTF8
    case missingHeader(String)
    case malformedDocument(String)
}
