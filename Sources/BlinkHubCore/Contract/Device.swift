import Foundation

// Push registration of a device (contract §5 as built 2026-12-03, plan §20).

/// `PUT /v1/devices/{deviceID}`: the device's APNs registration. A missing or null `apnsToken` unregisters push;
/// `appVersion` is kept when absent. `liveActivityPushToken` is stored and not used yet (reserved).
public struct DeviceUpdateRequest: Codable, Sendable, Equatable {
    /// The APNs device token in hex.
    public var apnsToken: String?
    /// `production` (TestFlight, App Store) or `sandbox` (a build run from Xcode). Required with a token.
    public var apnsEnvironment: String?
    public var appVersion: String?
    public var liveActivityPushToken: String?

    public init(apnsToken: String?, apnsEnvironment: String?, appVersion: String? = nil,
                liveActivityPushToken: String? = nil) {
        self.apnsToken = apnsToken
        self.apnsEnvironment = apnsEnvironment
        self.appVersion = appVersion
        self.liveActivityPushToken = liveActivityPushToken
    }
}

/// The answer to `PUT /v1/devices/{deviceID}`. `pushAvailable`: the server will push to this device (push is on, the
/// app has a key, a valid token is registered). When false the app relies on the stream and its own refresh.
public struct DeviceResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var deviceID: String
    public var apnsEnvironment: String?
    public var pushAvailable: Bool

    public init(deviceID: String, apnsEnvironment: String?, pushAvailable: Bool) {
        self.schemaVersion = 1
        self.deviceID = deviceID
        self.apnsEnvironment = apnsEnvironment
        self.pushAvailable = pushAvailable
    }
}

/// The answer to `POST /v1/devices/{deviceID}/push-test`. `result`: `sent`, `no-token`, `invalid-token` (APNs refused
/// the token; register a new one), `unavailable` (push is off or the app has no key), `failed` (APNs error; `reason`
/// is Apple's reason when there is one).
public struct PushTestResponse: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var result: String
    public var reason: String?

    public init(result: String, reason: String? = nil) {
        self.schemaVersion = 1
        self.result = result
        self.reason = reason
    }
}
