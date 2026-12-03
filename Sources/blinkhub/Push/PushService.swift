import BlinkHubCore
import Crypto
import Fluent
import Foundation
import Logging
import SQLKit

/// The enabled rows of `apns_key` with their `.p8` keys, loaded once on first use. The key file is read through
/// `credential` (in production: `$CREDENTIALS_DIRECTORY/<credential_name>`, filled by systemd `LoadCredential=`).
/// A missing or unreadable file is logged by key id and credential name, never by content.
actor APNsKeyStore {
    private let database: any Database
    private let credential: @Sendable (String) -> String?
    private let logger: Logger
    private var keys: [UInt16: APNsKey]?

    init(database: any Database, credential: @escaping @Sendable (String) -> String?, logger: Logger) {
        self.database = database
        self.credential = credential
        self.logger = logger
    }

    func key(_ rowID: UInt16) async -> APNsKey? {
        await all()[rowID]
    }

    func all() async -> [UInt16: APNsKey] {
        if let keys { return keys }
        let sql = database as! any SQLDatabase
        do {
            var loaded: [UInt16: APNsKey] = [:]
            let rows = try await sql.raw("""
                SELECT id, team_id, key_id, credential_name FROM apns_key WHERE enabled = 1 ORDER BY id
                """).all()
            for r in rows {
                let id = try r.decode(column: "id", as: UInt16.self)
                let team = try r.decode(column: "team_id", as: String.self)
                let keyID = try r.decode(column: "key_id", as: String.self)
                let name = try r.decode(column: "credential_name", as: String.self)
                guard let pem = credential(name), let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
                    logger.error("APNs key \(keyID): credential \(name) missing or not a P-256 key; its apps get no push")
                    continue
                }
                loaded[id] = APNsKey(rowID: id, teamID: team, keyID: keyID, signer: key)
            }
            logger.info("APNs keys loaded: \(loaded.values.map(\.keyID).sorted().joined(separator: ", "))")
            keys = loaded
            return loaded
        } catch {
            logger.warning("APNs keys not loaded: \(String(describing: error).prefix(200))")
            return [:]
        }
    }

    /// Reads a credential file from a directory; names with a path separator are refused.
    static func reader(directory: String?) -> @Sendable (String) -> String? {
        { name in
            guard let directory, !name.contains("/"), !name.hasPrefix(".") else { return nil }
            return try? String(contentsOfFile: directory + "/" + name, encoding: .utf8)
        }
    }
}

/// Backoffs and the alert budget, in memory (one process per instance), pruned hourly (plan §20).
actor PushState {
    private var devices: [UUID: (until: Date, delay: TimeInterval)] = [:]
    private var hosts: [String: (until: Date, delay: TimeInterval)] = [:]
    private var keys: [String: Date] = [:]
    private var alerts: [UUID: [Date]] = [:]
    private var lastPrune = Date.distantPast

    func alertBudget(device: UUID, now: Date) -> Int {
        let recent = (alerts[device] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        alerts[device] = recent
        return max(0, PushPolicy.alertsPerHour - recent.count)
    }

    func recordAlert(device: UUID, now: Date) { alerts[device, default: []].append(now) }

    func isDeviceThrottled(_ d: UUID, now: Date) -> Bool { (devices[d]?.until ?? .distantPast) > now }

    /// 1 minute, doubling up to 1 hour.
    func throttle(device d: UUID, now: Date) {
        let delay = min(3600, (devices[d]?.delay ?? 30) * 2)
        devices[d] = (now + delay, delay)
    }

    func clear(device d: UUID) { devices[d] = nil }

    func isHostBlocked(_ h: String, now: Date) -> Bool { (hosts[h]?.until ?? .distantPast) > now }

    /// 1 s, doubling up to 5 minutes.
    func fail(host h: String, now: Date) {
        let delay = min(300, (hosts[h]?.delay ?? 0.5) * 2)
        hosts[h] = (now + delay, delay)
    }

    func ok(host h: String) { hosts[h] = nil }

    func isKeyDisabled(_ k: String, now: Date) -> Bool { (keys[k] ?? .distantPast) > now }

    func disable(key k: String, now: Date) { keys[k] = now + 3600 }

    func prune(now: Date) {
        guard now.timeIntervalSince(lastPrune) >= 3600 else { return }
        lastPrune = now
        devices = devices.filter { $0.value.until > now }
        hosts = hosts.filter { $0.value.until > now }
        keys = keys.filter { $0.value > now }
        alerts = alerts.compactMapValues { list in
            let recent = list.filter { now.timeIntervalSince($0) < 3600 }
            return recent.isEmpty ? nil : recent
        }
    }
}

/// A device's push registration as stored.
struct PushTarget: Sendable {
    var deviceID: UUID
    var token: String
    var environment: APNsEnvironment
    var tokenAt: Date?
    var topic: String
    var apnsKeyID: UInt16
}

/// APNs for the dispatcher and the test endpoint: keys, client, backoffs, invalid-token marking.
struct PushService: Sendable {
    let database: any Database
    let client: APNsClient
    let keys: APNsKeyStore
    let state = PushState()
    let now: @Sendable () -> Date
    let logger: Logger

    /// Whether an app can be pushed to: it names a key that loaded.
    func hasKey(_ apnsKeyID: UInt16?) async -> Bool {
        guard let apnsKeyID else { return false }
        return await keys.key(apnsKeyID) != nil
    }

    /// The device's push registration, when it has a usable token and its app a key and topic.
    func target(device: UUID) async throws -> PushTarget? {
        let sql = database as! any SQLDatabase
        guard let r = try await sql.raw("""
            SELECT d.id, d.apns_token, d.apns_environment, d.apns_token_at, a.apns_topic, a.apns_key_id
            FROM device d JOIN app a ON a.id = d.app_id
            WHERE d.id = \(bind: device) AND d.revoked_at IS NULL AND d.apns_invalid_at IS NULL AND a.enabled = 1
            """).all().first
        else { return nil }
        return try Self.target(r)
    }

    static func target(_ r: any SQLRow) throws -> PushTarget? {
        guard let token = try r.decode(column: "apns_token", as: String?.self),
              let env = try r.decode(column: "apns_environment", as: String?.self).flatMap(APNsEnvironment.init),
              let topic = try r.decode(column: "apns_topic", as: String?.self),
              let key = try r.decode(column: "apns_key_id", as: UInt16?.self)
        else { return nil }
        return PushTarget(deviceID: try r.decode(column: "id", as: UUID.self), token: token, environment: env,
                          tokenAt: try r.decode(column: "apns_token_at", as: Date?.self), topic: topic, apnsKeyID: key)
    }

    /// Sends one notification with every backoff applied, and marks the token invalid when APNs says so.
    func deliver(_ n: APNsNotification, to target: PushTarget) async -> APNsOutcome {
        let now = now()
        await state.prune(now: now)
        guard let key = await keys.key(target.apnsKeyID) else { return .dropped(reason: "no key") }
        let host = "\(key.keyID)|\(target.environment.rawValue)"
        if await state.isKeyDisabled(key.keyID, now: now) { return .retryLater(reason: "key disabled") }
        if await state.isHostBlocked(host, now: now) { return .retryLater(reason: "backoff") }
        if await state.isDeviceThrottled(target.deviceID, now: now) { return .deviceThrottled }
        let outcome = await client.send(n, key: key, environment: target.environment)
        switch outcome {
        case .sent:
            await state.ok(host: host)
            await state.clear(device: target.deviceID)
        case .retryLater(let reason):
            await state.fail(host: host, now: now)
            logger.warning("APNs \(target.environment.rawValue) unavailable (\(reason)); backing off")
        case .deviceThrottled:
            await state.throttle(device: target.deviceID, now: now)
        case .keyRefused(let reason):
            await state.disable(key: key.keyID, now: now)
            logger.error("APNs refused \(key) (\(reason)); disabled for an hour")
        case .invalidToken(let reason, let since):
            if let since, let at = target.tokenAt, at > since { break }  // registered after Apple's verdict
            do {
                try await (database as! any SQLDatabase).raw("""
                    UPDATE device SET apns_invalid_at = \(bind: now)
                    WHERE id = \(bind: target.deviceID) AND apns_token = \(bind: target.token)
                    """).run()
                logger.info("APNs token of device \(target.deviceID.uuidString) invalid (\(reason))")
            } catch {
                logger.warning("could not mark an APNs token invalid: \(String(describing: error).prefix(200))")
            }
        case .dropped(let reason):
            logger.warning("APNs dropped a \(n.pushType.rawValue) push (\(reason))")
        }
        return outcome
    }
}
