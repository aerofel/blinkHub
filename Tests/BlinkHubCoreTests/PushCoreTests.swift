import BlinkHubCore
import Foundation
import Testing

struct PushCoreTests {
    static let t0 = Date(timeIntervalSince1970: 1_796_109_300)

    static func event(_ seq: UInt64, kind: String = "notam", icao: String? = "NWWW", ref: String? = "A0001/26",
                      action: String = "new", significance: Significance = .caution, lastMinute: Bool = false,
                      age: TimeInterval = 0, text: String? = nil) -> PushCandidate {
        PushCandidate(seq: seq, kind: kind, icao: icao, ref: ref, action: action, significance: significance,
                      lastMinute: lastMinute, createdAt: t0 - age, text: text)
    }

    struct ClassCase: Sendable, CustomTestStringConvertible {
        var kind: String
        var action: String
        var significance: Significance
        var lastMinute: Bool
        var expected: PushClass
        var testDescription: String { "\(kind) \(action) \(significance) lastMinute=\(lastMinute) → \(expected)" }
    }

    static let classCases: [ClassCase] = [
        .init(kind: "notam", action: "new", significance: .caution, lastMinute: true, expected: .alert),
        .init(kind: "notam", action: "new", significance: .critical, lastMinute: false, expected: .alert),
        .init(kind: "notam", action: "replace", significance: .caution, lastMinute: true, expected: .alert),
        .init(kind: "notam", action: "cancel", significance: .caution, lastMinute: true, expected: .alert),
        .init(kind: "notam", action: "new", significance: .caution, lastMinute: false, expected: .background),
        .init(kind: "notam", action: "cancel", significance: .info, lastMinute: false, expected: .none),
        .init(kind: "notam", action: "remove", significance: .info, lastMinute: false, expected: .none),
        .init(kind: "metar", action: "new", significance: .caution, lastMinute: false, expected: .background),
        .init(kind: "metar", action: "new", significance: .info, lastMinute: false, expected: .none),
        .init(kind: "taf", action: "new", significance: .caution, lastMinute: false, expected: .background),
        .init(kind: "sigmet", action: "new", significance: .caution, lastMinute: false, expected: .background),
        .init(kind: "sigmet", action: "cancel", significance: .info, lastMinute: false, expected: .none),
        .init(kind: "advisory", action: "new", significance: .caution, lastMinute: false, expected: .background),
        .init(kind: "subscription.expired", action: "cancel", significance: .info, lastMinute: false, expected: .none),
    ]

    @Test(arguments: classCases)
    func `Each event has its push class`(_ c: ClassCase) {
        let e = Self.event(1, kind: c.kind, action: c.action, significance: c.significance, lastMinute: c.lastMinute)
        #expect(PushPolicy.classify(e) == c.expected)
    }

    @Test func `A single alert names the airport and the NOTAM, critical NOTAMs come first when folded`() throws {
        let one = PushPolicy.plan(events: [Self.event(3, lastMinute: true, text: "A0001/26 RWY 09/27 CLSD")],
                                  now: Self.t0, owed: false, lastBackgroundAt: nil, alertBudget: 12)
        let alert = try #require(one.alert)
        #expect(alert.title == "NWWW · new NOTAM")
        #expect(alert.body == "A0001/26 RWY 09/27 CLSD")
        #expect(alert.collapseID == "NWWW A0001/26")
        #expect(one.background == nil && !one.backgroundOwed)

        let replaced = PushPolicy.fold([Self.event(4, action: "replace", lastMinute: true)])
        #expect(replaced.title == "NWWW · NOTAM replaced")
        let cancelled = PushPolicy.fold([Self.event(4, action: "cancel", lastMinute: true)])
        #expect(cancelled.title == "NWWW · NOTAM cancelled" && cancelled.body == "A0001/26 cancelled")

        let folded = PushPolicy.fold([
            Self.event(5, ref: "A0005/26", lastMinute: true, text: "A0005/26 TWY B CLSD"),
            Self.event(6, icao: "NFFN", ref: "A0006/26", significance: .critical, text: "A0006/26 AD CLSD"),
            Self.event(7, ref: "A0007/26", lastMinute: true),
        ])
        #expect(folded.title == "3 NOTAMs · NFFN, NWWW")
        #expect(folded.body == "A0006/26 AD CLSD (+2 more)")
        #expect(folded.event.seq == 6 && folded.collapseID == nil && folded.count == 3)
        #expect(PushPolicy.fold([Self.event(1, lastMinute: true), Self.event(2, ref: "A0002/26", lastMinute: true)])
            .title == "NWWW · 2 NOTAMs")
    }

    @Test func `Stale events push nothing`() {
        let plan = PushPolicy.plan(events: [Self.event(1, lastMinute: true, age: 601),
                                            Self.event(2, kind: "metar", age: 900)],
                                   now: Self.t0, owed: false, lastBackgroundAt: nil, alertBudget: 12)
        #expect(plan == PushPlan())
    }

    @Test func `Background pushes wait 15 minutes and are owed meanwhile; an alert replaces them`() {
        let events = [Self.event(1, kind: "metar"), Self.event(2, kind: "taf", significance: .info)]
        let due = PushPolicy.plan(events: events, now: Self.t0, owed: false, lastBackgroundAt: Self.t0 - 900,
                                  alertBudget: 12)
        #expect(due.background?.seq == 2)  // the newest event, so seq is the subscription's lastSeq
        let early = PushPolicy.plan(events: events, now: Self.t0, owed: false, lastBackgroundAt: Self.t0 - 300,
                                    alertBudget: 12)
        #expect(early.background == nil && early.backgroundOwed)
        let infoOnly = PushPolicy.plan(events: [Self.event(3, kind: "metar", significance: .info)], now: Self.t0,
                                       owed: true, lastBackgroundAt: Self.t0 - 1000, alertBudget: 12)
        #expect(infoOnly.background?.seq == 3)
        let withAlert = PushPolicy.plan(events: events + [Self.event(3, significance: .critical)], now: Self.t0,
                                        owed: true, lastBackgroundAt: nil, alertBudget: 12)
        #expect(withAlert.alert != nil && withAlert.background == nil && !withAlert.backgroundOwed)
    }

    @Test func `Alerts beyond the hourly budget fold into a background push`() {
        let plan = PushPolicy.plan(events: [Self.event(9, lastMinute: true)], now: Self.t0, owed: false,
                                   lastBackgroundAt: nil, alertBudget: 0)
        #expect(plan.alert == nil && plan.background?.seq == 9)
    }

    static let key = PushPayload.EventKey(subscriptionID: "6f1c2d0e-0000-4000-8000-000000000001", seq: 42,
                                          kind: "notam", icao: "WAAA", ref: "A2210/26")

    @Test func `Alert and background payloads have the documented shape`() throws {
        let alert = String(decoding: PushPayload.alert(title: "WAAA · new NOTAM", body: "A2210/26 RWY CLSD",
                                                       key: Self.key), as: UTF8.self)
        #expect(alert == #"{"aps":{"alert":{"body":"A2210/26 RWY CLSD","title":"WAAA · new NOTAM"},"interruption-level":"time-sensitive","sound":"default","thread-id":"6f1c2d0e-0000-4000-8000-000000000001"},"starlog":{"icao":"WAAA","kind":"notam","ref":"A2210/26","seq":42,"subscriptionID":"6f1c2d0e-0000-4000-8000-000000000001"}}"#)
        let background = String(decoding: PushPayload.background(key: Self.key), as: UTF8.self)
        #expect(background == #"{"aps":{"content-available":1},"starlog":{"icao":"WAAA","kind":"notam","ref":"A2210/26","seq":42,"subscriptionID":"6f1c2d0e-0000-4000-8000-000000000001"}}"#)
        struct Wrapper: Decodable { var starlog: PushPayload.EventKey }
        let decoded = try JSONDecoder().decode(Wrapper.self, from: PushPayload.background(key: Self.key))
        #expect(decoded.starlog == Self.key)
    }

    @Test(arguments: [180, 5000])
    func `Payloads stay within 4 KB and cut text on a character boundary`(_ length: Int) {
        let long = String(repeating: "Ä🛬", count: length)
        let body = PushPolicy.body(Self.event(1, text: long), more: 0)
        #expect(body.count == PushPolicy.bodyCharacters && body.hasSuffix("…"))
        let huge = PushPayload.alert(title: long, body: long, key: Self.key)
        #expect(huge.count <= PushPayload.maxBytes)
        #expect(String(data: huge, encoding: .utf8) != nil)
        #expect((try? JSONSerialization.jsonObject(with: huge)) != nil)
    }

    @Test func `Device wire types and prevSeq round-trip; an event without prevSeq decodes`() throws {
        let request = DeviceUpdateRequest(apnsToken: String(repeating: "ab", count: 32), apnsEnvironment: "sandbox",
                                          appVersion: "1.4.0")
        let data = try WireJSON.encoder().encode(request)
        #expect(try WireJSON.decoder().decode(DeviceUpdateRequest.self, from: data) == request)
        let response = DeviceResponse(deviceID: "D", apnsEnvironment: "production", pushAvailable: true)
        #expect(try WireJSON.decoder().decode(DeviceResponse.self, from: WireJSON.encoder().encode(response)) == response)

        let event = Event(seq: 7, eventID: "e", kind: "metar", icao: "NWWW", ref: "NWWW", action: "new",
                          issuedAt: nil, sentAt: Self.t0, significance: .info, lastMinute: false, prevSeq: 4)
        let text = String(decoding: try WireJSON.encoder().encode(event), as: UTF8.self)
        #expect(text.contains(#""prevSeq":4"#))
        #expect(try WireJSON.decoder().decode(Event.self, from: Data(text.utf8)) == event)
        var plain = event
        plain.prevSeq = nil
        let plainText = String(decoding: try WireJSON.encoder().encode(plain), as: UTF8.self)
        #expect(!plainText.contains("prevSeq"))
        #expect(try WireJSON.decoder().decode(Event.self, from: Data(plainText.utf8)).prevSeq == nil)
    }
}
