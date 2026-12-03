import BlinkHubCore
import Foundation
import Testing

/// Every example of `docs/ops-openapi.yaml` (in `docs/examples-ops/`) decodes with the wire types and is referenced by
/// the document; the document's schema references into the app contract exist.
struct OpsOpenAPIExampleTests {
    static let docs = OpenAPIExampleTests.docs

    static func decoder(for file: String) -> ((Data) throws -> Any)? {
        func d<T: Decodable>(_ type: T.Type) -> (Data) throws -> Any { { try WireJSON.decoder().decode(T.self, from: $0) } }
        switch file {
        case "status.json": return d(OpsStatusResponse.self)
        case "notam-search.json": return d(OpsNotamSearchResponse.self)
        case "watch-request.json": return d(OpsWatchRequest.self)
        case "watch.json": return d(OpsWatchResponse.self)
        case "watches.json": return d(OpsWatchesResponse.self)
        default: return file.hasPrefix("error-") ? d(ErrorBody.self) : nil
        }
    }

    static var exampleFiles: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: docs.appendingPathComponent("examples-ops").path)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
    }

    @Test(arguments: exampleFiles)
    func `Every operator API example decodes with the wire types`(_ file: String) throws {
        let decode = try #require(Self.decoder(for: file), "no wire type mapped for \(file)")
        _ = try decode(try Data(contentsOf: Self.docs.appendingPathComponent("examples-ops/\(file)")))
        let yaml = try String(contentsOf: Self.docs.appendingPathComponent("ops-openapi.yaml"), encoding: .utf8)
        #expect(yaml.contains("externalValue: examples-ops/\(file)"))
    }

    @Test func `References into the app contract name existing schemas`() throws {
        let ops = try String(contentsOf: Self.docs.appendingPathComponent("ops-openapi.yaml"), encoding: .utf8)
        let app = try String(contentsOf: Self.docs.appendingPathComponent("openapi.yaml"), encoding: .utf8)
        let names = Set(ops.matches(of: /openapi\.yaml#\/components\/schemas\/([A-Za-z]+)/).map { String($0.1) })
        #expect(names.count >= 8)
        for name in names { #expect(app.contains("\n    \(name):\n"), "\(name) missing in openapi.yaml") }
        #expect(Self.exampleFiles.count >= 5)
    }

    @Test func `A watch without validUntil decodes and encodes without it`() throws {
        let watch = OpsWatch(name: "w", airports: ["NWWW"], firs: [], corridor: nil, limits: nil, products: ["notam"],
                             validUntil: nil, lastSeq: 0, createdAt: Date(timeIntervalSince1970: 0),
                             updatedAt: Date(timeIntervalSince1970: 0))
        let text = String(decoding: try WireJSON.encoder().encode(watch), as: UTF8.self)
        #expect(!text.contains("validUntil"))
        #expect(try WireJSON.decoder().decode(OpsWatch.self, from: Data(text.utf8)) == watch)
    }
}
