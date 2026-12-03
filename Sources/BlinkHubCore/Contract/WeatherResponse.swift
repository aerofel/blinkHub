/// `GET /v1/weather` (contract §4): the latest METAR, the latest and previous TAF per station, and coverage per id.
public struct WeatherResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var metars: [Metar]
    public var tafs: [Taf]
    public var coverage: [String: Coverage]
    /// Ids of the notices in `GET /v1/meta` that apply (Phase 6).
    public var notices: [String]

    public init(metars: [Metar], tafs: [Taf], coverage: [String: Coverage]) {
        self.schemaVersion = 1
        self.metars = metars
        self.tafs = tafs
        self.coverage = coverage
        self.notices = Notices.weather
    }
}
