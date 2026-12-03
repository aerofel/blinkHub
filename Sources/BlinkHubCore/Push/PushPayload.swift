import Foundation

/// The APNs payloads of contract §7 (as built 2026-12-03). Both carry the custom `starlog` key: the event without its
/// item, so the app knows which subscription to sync and from which sequence.
public enum PushPayload {
    /// APNs refuses larger payloads (`PayloadTooLarge`).
    public static let maxBytes = 4096

    /// The `starlog` key.
    public struct EventKey: Codable, Sendable, Equatable {
        public var subscriptionID: String
        public var seq: UInt64
        public var kind: String
        public var icao: String?
        public var ref: String?

        public init(subscriptionID: String, seq: UInt64, kind: String, icao: String?, ref: String?) {
            self.subscriptionID = subscriptionID
            self.seq = seq
            self.kind = kind
            self.icao = icao
            self.ref = ref
        }

        public init(subscriptionID: String, event e: PushCandidate) {
            self.init(subscriptionID: subscriptionID, seq: e.seq, kind: e.kind, icao: e.icao, ref: e.ref)
        }
    }

    struct Alert: Encodable {
        var title: String
        var body: String
    }

    struct APS: Encodable {
        var alert: Alert?
        var sound: String?
        var interruptionLevel: String?
        var threadID: String?
        var contentAvailable: Int?

        enum CodingKeys: String, CodingKey {
            case alert, sound
            case interruptionLevel = "interruption-level"
            case threadID = "thread-id"
            case contentAvailable = "content-available"
        }
    }

    struct Body: Encodable {
        var aps: APS
        var starlog: EventKey
    }

    /// `{"aps":{"alert":{"title","body"},"interruption-level":"time-sensitive","sound":"default","thread-id"},
    /// "starlog":{…}}`. `thread-id` is the subscription, so iOS groups a flight's notifications. The body is shortened
    /// (never the `starlog` key) until the payload fits in `maxBytes`.
    public static func alert(title: String, body: String, key: EventKey) -> Data {
        var title = title, body = body
        while true {
            let data = encode(Body(aps: APS(alert: Alert(title: title, body: body), sound: "default",
                                            interruptionLevel: "time-sensitive", threadID: key.subscriptionID),
                                   starlog: key))
            if data.count <= maxBytes { return data }
            if body.count > 1 {
                body = PushPolicy.truncate(body, to: body.count / 2)
            } else {
                title = PushPolicy.truncate(title, to: max(1, title.count / 2))
            }
        }
    }

    /// `{"aps":{"content-available":1},"starlog":{…}}`.
    public static func background(key: EventKey) -> Data {
        encode(Body(aps: APS(contentAvailable: 1), starlog: key))
    }

    static func encode(_ body: Body) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(body)) ?? Data()
    }
}
