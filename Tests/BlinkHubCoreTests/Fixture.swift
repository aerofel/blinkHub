import Foundation

/// Recorded and hand-made fixtures under `Tests/Fixtures/`, found from this file's path (no bundle resources, so the
/// same code works on macOS and Linux).
enum Fixture {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func data(_ path: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path))
    }
}
