/// `GET /v1/weather` (contract §4): the latest METAR, the latest and previous TAF per station, and coverage per id.
public struct WeatherResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var metars: [Metar]
    public var tafs: [Taf]
    public var coverage: [String: Coverage]

    public init(metars: [Metar], tafs: [Taf], coverage: [String: Coverage]) {
        self.schemaVersion = 1
        self.metars = metars
        self.tafs = tafs
        self.coverage = coverage
    }
}
