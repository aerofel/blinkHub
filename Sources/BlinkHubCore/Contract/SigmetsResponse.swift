/// `GET /v1/sigmets` (contract §4). `complete` means "everything NOAA currently publishes" (plan §6.12 row 14).
public struct SigmetsResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var sigmets: [Sigmet]
    public var complete: Bool

    public init(sigmets: [Sigmet], complete: Bool) {
        self.schemaVersion = 1
        self.sigmets = sigmets
        self.complete = complete
    }
}
