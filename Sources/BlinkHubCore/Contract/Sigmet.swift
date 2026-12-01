import Foundation

/// The area of one SIGMET: an open polygon ring of `[lat, lon]` pairs, or the location text when nothing can be drawn.
public enum SigmetArea: Codable, Sendable, Equatable {
    case polygon([[Double]])
    case undrawn(String)

    private enum CodingKeys: String, CodingKey { case polygon, undrawn }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let ring = try c.decodeIfPresent([[Double]].self, forKey: .polygon) {
            self = .polygon(ring)
        } else {
            self = .undrawn(try c.decode(String.self, forKey: .undrawn))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .polygon(let ring): try c.encode(ring, forKey: .polygon)
        case .undrawn(let text): try c.encode(text, forKey: .undrawn)
        }
    }
}

/// One area of a SIGMET as served (contract §3). A bulletin with several areas gives ids ending `-a`, `-b`, …
public struct Sigmet: Codable, Sendable, Equatable {
    public var id: String
    public var fir: String
    public var sequence: String
    public var phenomenon: String
    public var area: SigmetArea
    public var baseFL: Int?
    public var topFL: Int?
    public var validFrom: Date
    public var validTo: Date
    public var movement: String?
    public var isCancelled: Bool
    public var raw: String
    public var source: SourceInfo

    public init(id: String, fir: String, sequence: String, phenomenon: String, area: SigmetArea, baseFL: Int?,
                topFL: Int?, validFrom: Date, validTo: Date, movement: String?, isCancelled: Bool, raw: String,
                source: SourceInfo) {
        self.id = id
        self.fir = fir
        self.sequence = sequence
        self.phenomenon = phenomenon
        self.area = area
        self.baseFL = baseFL
        self.topFL = topFL
        self.validFrom = validFrom
        self.validTo = validTo
        self.movement = movement
        self.isCancelled = isCancelled
        self.raw = raw
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case id, fir, sequence, phenomenon, area, baseFL, topFL, validFrom, validTo, movement, isCancelled, raw, source
    }

    /// Written by hand only so that `baseFL`, `topFL` and `movement` appear as `null` when absent, as in the contract.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(fir, forKey: .fir)
        try c.encode(sequence, forKey: .sequence)
        try c.encode(phenomenon, forKey: .phenomenon)
        try c.encode(area, forKey: .area)
        try c.encode(baseFL, forKey: .baseFL)
        try c.encode(topFL, forKey: .topFL)
        try c.encode(validFrom, forKey: .validFrom)
        try c.encode(validTo, forKey: .validTo)
        try c.encode(movement, forKey: .movement)
        try c.encode(isCancelled, forKey: .isCancelled)
        try c.encode(raw, forKey: .raw)
        try c.encode(source, forKey: .source)
    }
}
