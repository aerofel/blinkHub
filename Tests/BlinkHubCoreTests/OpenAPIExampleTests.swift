import BlinkHubCore
import Foundation
import Testing

/// Every example of `docs/openapi.yaml` (in `docs/examples/`) decodes with the wire types, and every example file is
/// referenced by the document.
struct OpenAPIExampleTests {
    static let docs = Fixture.root.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs")

    static func decoder(for file: String) -> ((Data) throws -> Any)? {
        func d<T: Decodable>(_ type: T.Type) -> (Data) throws -> Any { { try WireJSON.decoder().decode(T.self, from: $0) } }
        switch file {
        case "meta.json": return d(MetaResponse.self)
        case "weather.json": return d(WeatherResponse.self)
        case "sigmets.json": return d(SigmetsResponse.self)
        case "notams.json", "notams-delta.json": return d(NotamsResponse.self)
        case "advisories.json", "advisories-delta.json": return d(AdvisoriesResponse.self)
        case "challenge-request.json": return d(ChallengeRequest.self)
        case "challenge.json": return d(ChallengeResponse.self)
        case "register-request.json": return d(RegisterRequest.self)
        case "token-request.json": return d(TokenRequest.self)
        case "token.json": return d(TokenResponse.self)
        case "subscription-request.json": return d(SubscriptionRequest.self)
        case "subscription.json": return d(SubscriptionResponse.self)
        case "snapshot.json": return d(SnapshotResponse.self)
        case "changes.json", "changes-empty.json": return d(ChangesResponse.self)
        case "stream-event.json": return d(Event.self)
        case "device-request.json": return d(DeviceUpdateRequest.self)
        case "device.json": return d(DeviceResponse.self)
        case "push-test.json": return d(PushTestResponse.self)
        case "bundle.json": return d(BundleResponse.self)
        default: return file.hasPrefix("error-") ? d(ErrorBody.self) : nil
        }
    }

    static var exampleFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: docs.appendingPathComponent("examples").path)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
    }

    @Test(arguments: exampleFiles)
    func `Every OpenAPI example decodes with the wire types`(_ file: String) throws {
        let decode = try #require(Self.decoder(for: file), "no wire type mapped for \(file)")
        _ = try decode(try Data(contentsOf: Self.docs.appendingPathComponent("examples/\(file)")))
        let yaml = try String(contentsOf: Self.docs.appendingPathComponent("openapi.yaml"), encoding: .utf8)
        #expect(yaml.contains("externalValue: examples/\(file)"))
    }

    @Test func `The example set is not empty`() {
        #expect(Self.exampleFiles.count >= 10)
    }
}
