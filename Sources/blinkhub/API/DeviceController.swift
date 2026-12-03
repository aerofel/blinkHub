import BlinkHubCore
import Fluent
import Foundation
import SQLKit
import Vapor

/// The bearer's own device (contract §5 as built 2026-12-03, plan §20 task 11):
///
/// - `PUT /v1/devices/{deviceID}`: APNs token and environment, app version; another device's id is `404`.
/// - `POST /v1/devices/{deviceID}/push-test`: one test alert to the device's token, at most one per minute.
struct DeviceController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let devices = routes.grouped("devices")
        devices.on(.PUT, ":deviceID", body: .collect(maxSize: "4kb"), use: update)
        devices.post(":deviceID", "push-test", use: pushTest)
    }

    func update(req: Request) async throws -> DeviceResponse {
        let id = try Self.own(req)
        let body = try req.content.decode(DeviceUpdateRequest.self)
        let token = try Self.hexToken(body.apnsToken, name: "apnsToken")
        let live = try Self.hexToken(body.liveActivityPushToken, name: "liveActivityPushToken")
        let environment: String?
        if token != nil {
            guard let env = body.apnsEnvironment, APNsEnvironment(rawValue: env) != nil else {
                throw APIError.badRequest("apnsEnvironment is production or sandbox")
            }
            environment = env
        } else {
            environment = nil
        }
        let now = req.hub.now()
        let keyID = try await req.db.transaction { db -> UInt16? in
            let sql = db as! any SQLDatabase
            guard let row = try await sql.raw("""
                SELECT d.app_id, d.apns_token, d.apns_environment, d.apns_invalid_at, a.apns_key_id
                FROM device d JOIN app a ON a.id = d.app_id WHERE d.id = \(bind: id) FOR UPDATE
                """).all().first
            else { throw APIError(status: .notFound, code: "not_found", message: "no such device") }
            let appID = try row.decode(column: "app_id", as: UInt16.self)
            let unchanged = try row.decode(column: "apns_token", as: String?.self) == token
                && row.decode(column: "apns_environment", as: String?.self) == environment
                && row.decode(column: "apns_invalid_at", as: Date?.self) == nil
            if !unchanged {
                try await sql.raw("""
                    UPDATE device SET apns_token = \(bind: token), apns_environment = \(bind: environment),
                      apns_token_at = \(bind: token == nil ? nil : now), apns_invalid_at = NULL
                    WHERE id = \(bind: id)
                    """).run()
            }
            if let token {
                // A reinstall gets a new device; the token now belongs here only.
                try await sql.raw("""
                    UPDATE device SET apns_token = NULL, apns_environment = NULL, apns_token_at = NULL
                    WHERE app_id = \(bind: appID) AND apns_token = \(bind: token) AND id <> \(bind: id)
                    """).run()
            }
            try await sql.raw("""
                UPDATE device SET live_activity_token = \(bind: live),
                  app_version = COALESCE(\(bind: body.appVersion.map { String($0.prefix(32)) }), app_version),
                  updated_at = \(bind: now)
                WHERE id = \(bind: id)
                """).run()
            return try row.decode(column: "apns_key_id", as: UInt16?.self)
        }
        let hasKey = await req.hub.push?.hasKey(keyID) ?? false
        let available = token != nil && hasKey
        return DeviceResponse(deviceID: id.uuidString, apnsEnvironment: environment, pushAvailable: available)
    }

    func pushTest(req: Request) async throws -> PushTestResponse {
        let id = try Self.own(req)
        if let retry = await req.hub.pushTestLimiter.hit("push-test:" + id.uuidString) {
            throw APIError.tooManyRequests(retryAfter: retry)
        }
        guard let push = req.hub.push else { return PushTestResponse(result: "unavailable") }
        let sql = req.db as! any SQLDatabase
        guard let row = try await sql.raw("""
            SELECT d.apns_token, d.apns_invalid_at, a.apns_key_id FROM device d JOIN app a ON a.id = d.app_id
            WHERE d.id = \(bind: id)
            """).all().first
        else { throw APIError(status: .notFound, code: "not_found", message: "no such device") }
        guard try row.decode(column: "apns_token", as: String?.self) != nil else {
            return PushTestResponse(result: "no-token")
        }
        guard try row.decode(column: "apns_invalid_at", as: Date?.self) == nil else {
            return PushTestResponse(result: "invalid-token")
        }
        guard await push.hasKey(try row.decode(column: "apns_key_id", as: UInt16?.self)),
              let target = try await push.target(device: id)
        else { return PushTestResponse(result: "unavailable") }
        let key = PushPayload.EventKey(subscriptionID: "", seq: 0, kind: "test", icao: nil, ref: nil)
        let n = APNsNotification(deviceToken: target.token, topic: target.topic, pushType: .alert,
                                 payload: PushPayload.alert(title: "blinkHub", body: "Test notification", key: key),
                                 expiration: nil, collapseID: "blinkhub-test")
        switch await push.deliver(n, to: target) {
        case .sent: return PushTestResponse(result: "sent")
        case .invalidToken(let reason, _): return PushTestResponse(result: "invalid-token", reason: reason)
        case .deviceThrottled: return PushTestResponse(result: "failed", reason: "TooManyRequests")
        case .retryLater(let reason), .keyRefused(let reason), .dropped(let reason):
            return PushTestResponse(result: "failed", reason: reason)
        }
    }

    /// The path's device id, which must be the bearer's (another id is not revealed: `404`).
    static func own(_ req: Request) throws -> UUID {
        let session = try req.auth.require(DeviceSession.self)
        guard let text = req.parameters.get("deviceID"), let id = UUID(uuidString: text), id == session.deviceID else {
            throw APIError(status: .notFound, code: "not_found", message: "no such device")
        }
        return id
    }

    /// A hex token, 64 to 200 characters, even length, returned in lower case; nil stays nil.
    static func hexToken(_ value: String?, name: String) throws -> String? {
        guard let value else { return nil }
        guard (64 ... 200).contains(value.utf8.count), value.utf8.count % 2 == 0, value.utf8.allSatisfy({
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
        }) else { throw APIError.badRequest("\(name) is 64 to 200 hexadecimal characters") }
        return value.lowercased()
    }
}

extension DeviceUpdateRequest: Content {}
extension DeviceResponse: Content {}
extension PushTestResponse: Content {}
