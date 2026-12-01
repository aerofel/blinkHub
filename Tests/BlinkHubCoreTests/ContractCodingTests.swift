import BlinkHubCore
import Foundation
import Testing

/// The contract's own examples (Tests/Fixtures/contract) decode into the wire types and re-encode to equivalent JSON.
struct ContractCodingTests {
    enum Example: String, CaseIterable, Sendable {
        case metar, taf, error
        case sigmetPolygon = "sigmet-polygon"
        case sigmetUndrawn = "sigmet-undrawn"
        case weatherResponse = "weather-response"
        case sigmetsResponse = "sigmets-response"

        func roundTrip(_ data: Data) throws -> Data {
            switch self {
            case .metar: try Self.roundTrip(Metar.self, data)
            case .taf: try Self.roundTrip(Taf.self, data)
            case .error: try Self.roundTrip(ErrorBody.self, data)
            case .sigmetPolygon, .sigmetUndrawn: try Self.roundTrip(Sigmet.self, data)
            case .weatherResponse: try Self.roundTrip(WeatherResponse.self, data)
            case .sigmetsResponse: try Self.roundTrip(SigmetsResponse.self, data)
            }
        }

        static func roundTrip<T: Codable>(_ type: T.Type, _ data: Data) throws -> Data {
            try WireJSON.encoder().encode(try WireJSON.decoder().decode(T.self, from: data))
        }
    }

    @Test(arguments: Example.allCases)
    func `Contract example decodes and re-encodes to equivalent JSON`(_ example: Example) throws {
        let original = try Fixture.data("contract/\(example.rawValue).json")
        let encoded = try example.roundTrip(original)
        // Equivalent JSON: both parsed and written again with sorted keys (no Foundation bridging, so this runs
        // the same way on Linux).
        func canonical(_ data: Data) throws -> Data {
            try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: data),
                                       options: [.sortedKeys])
        }
        #expect(try canonical(original) == (try canonical(encoded)))
    }

    @Test func `Times are ISO 8601 UTC with Z and no fraction`() throws {
        let metar = Metar(station: "NWWW", raw: "x", observedAt: Date(timeIntervalSince1970: 1_796_109_300.25),
                          isCorrected: false, source: SourceInfo(provider: "noaa",
                                                                 fetchedAt: Date(timeIntervalSince1970: 1_796_109_300)))
        let text = String(decoding: try WireJSON.encoder().encode(metar), as: UTF8.self)
        #expect(text.contains("\"observedAt\":\"2026-12-01T07:15:00Z\""))
    }

    @Test func `A SIGMET without levels or movement encodes explicit nulls`() throws {
        let data = try Fixture.data("contract/sigmet-undrawn.json")
        let sigmet = try WireJSON.decoder().decode(Sigmet.self, from: data)
        let text = String(decoding: try WireJSON.encoder().encode(sigmet), as: UTF8.self)
        #expect(text.contains("\"baseFL\":null"))
        #expect(text.contains("\"movement\":null"))
        #expect(sigmet.area == .undrawn("OBS W OF E10040"))
    }
}
