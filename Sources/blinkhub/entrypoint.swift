import Foundation
import Logging
import Vapor

@main
enum Entrypoint {
    static func main() async throws {
        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)
        let app = try await Application.make(env)
        do {
            // Read after Application.make, which loads `.env` files in development and testing.
            let config = try AppConfig.load(from: ProcessInfo.processInfo.environment)
            try await configure(app, config: config, dependencies: Dependencies())
            try await app.execute()
        } catch {
            switch error {
            case let e as AppConfig.ConfigError:
                // The message names the variable, never its value.
                FileHandle.standardError.write(Data("blinkhub: \(e.description)\n".utf8))
            case let e as CommandFailure:
                FileHandle.standardError.write(Data("blinkhub: \(e.description)\n".utf8))
            default:
                app.logger.report(error: error)
            }
            try? await app.asyncShutdown()
            exit(1)
        }
        try await app.asyncShutdown()
    }
}
