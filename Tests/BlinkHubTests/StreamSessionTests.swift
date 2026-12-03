import BlinkHubCore
import Foundation
import Testing

@testable import blinkhub

/// A socket that records what the session writes. It answers pings itself unless told not to, and can hang writes.
final class FakeSocket: StreamSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var _frames: [String] = []
    private var _pings: [String] = []
    private var _closeCode: UInt16?
    var answersPings = true
    var hangsWrites = false
    weak var session: StreamSession?

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var frames: [String] { locked { _frames } }
    var pings: [String] { locked { _pings } }
    var closeCode: UInt16? { locked { _closeCode } }

    var events: [Event] {
        frames.compactMap { try? WireJSON.decoder().decode(Event.self, from: Data($0.utf8)) }
    }

    func send(_ text: String) async throws {
        if hangsWrites { try await Task.sleep(for: .seconds(60)) }
        locked { _frames.append(text) }
    }

    func ping(_ data: Data) async throws {
        locked { _pings.append(String(decoding: data, as: UTF8.self)) }
        if answersPings, let session { await session.pong(data) }
    }

    func close(code: UInt16) async {
        locked { if _closeCode == nil { _closeCode = code } }
    }
}

/// Pages served from a list of events; the state and token validity can be changed by the test.
final class FakeSource: StreamSource, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Event] = []
    private var _state: StreamPage.State = .live
    private var _tokenOK = true
    let limit: Int

    init(limit: Int = 300) { self.limit = limit }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func append(_ seqs: ClosedRange<UInt64>, kind: String = "notam") {
        locked {
            for seq in seqs {
                events.append(Event(seq: seq, eventID: "e\(seq)", kind: kind, icao: "NWWW", ref: "A\(seq)/26",
                                    action: "new", issuedAt: nil, sentAt: Date(timeIntervalSince1970: 0),
                                    significance: .caution, lastMinute: false))
            }
        }
    }

    var state: StreamPage.State {
        get { locked { _state } }
        set { locked { _state = newValue } }
    }

    var tokenOK: Bool {
        get { locked { _tokenOK } }
        set { locked { _tokenOK = newValue } }
    }

    func page(after: UInt64) async throws -> StreamPage {
        locked {
            let rest = events.filter { $0.seq > after }
            let page = Array(rest.prefix(limit))
            let more = rest.count > limit
            // Every other event is coalesced away (the client must not see a gap), the last one is always kept.
            let kept = page.enumerated().filter { $0.offset % 2 == 1 || $0.offset == page.count - 1 }.map(\.element)
            return StreamPage(events: kept, lastSeq: page.last?.seq ?? after, more: more,
                              state: more ? .live : _state)
        }
    }

    func tokenValid() async throws -> Bool { tokenOK }
}

/// Waits until `condition` holds, for at most `seconds`.
func eventually(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

struct StreamSessionTests {
    static func settings(ping: Duration = .seconds(60)) -> StreamSettings {
        var s = StreamSettings()
        s.defaultPing = ping
        s.writeTimeout = .milliseconds(300)
        s.tokenRecheck = .milliseconds(100)
        s.batch = 4
        return s
    }

    static func start(after: UInt64 = 0, socket: FakeSocket, source: FakeSource, ping: Duration = .seconds(60))
        -> (StreamSession, Task<Void, Never>) {
        let session = StreamSession(subscriptionID: UUID(), deviceID: UUID(), after: after, socket: socket,
                                    source: source, pingInterval: ping, settings: settings(ping: ping))
        socket.session = session
        return (session, Task { await session.run() })
    }

    @Test func `Catch-up comes in batches with prevSeq, each batch acknowledged by a pong`() async throws {
        let socket = FakeSocket(), source = FakeSource(limit: 4)
        source.append(4 ... 13)
        let (session, task) = Self.start(after: 3, socket: socket, source: source)
        #expect(await eventually { await session.sentSeq == 13 })
        let events = socket.events
        // Pages 4–7, 8–11, 12–13; coalescing keeps 5, 7, 9, 11, 13.
        #expect(events.map(\.seq) == [5, 7, 9, 11, 13])
        #expect(events.map(\.prevSeq) == [3, 5, 7, 9, 11])
        #expect(socket.pings == ["7", "11", "13"])
        #expect(await session.ackedSeq == 13)

        // Live: a wake sends only what is new.
        source.append(14 ... 14)
        session.wake()
        #expect(await eventually { socket.events.last?.seq == 14 })
        #expect(socket.events.last?.prevSeq == 13)
        await session.close(StreamClose.goingAway)
        await task.value
        #expect(socket.closeCode == StreamClose.goingAway)
    }

    @Test func `A socket that answers pings stays open; one that does not is closed after one interval`() async throws {
        let live = FakeSocket(), quiet = FakeSocket(), source = FakeSource()
        quiet.answersPings = false
        let (a, ta) = Self.start(socket: live, source: source, ping: .milliseconds(100))
        let (b, tb) = Self.start(socket: quiet, source: source, ping: .milliseconds(100))
        #expect(await eventually { quiet.closeCode != nil })
        #expect(quiet.closeCode == StreamClose.timeout)
        #expect((1 ... 2).contains(quiet.pings.count))  // a later tick found the ping unanswered
        try await Task.sleep(for: .milliseconds(300))
        #expect(live.closeCode == nil && live.pings.count >= 3)
        await a.close(StreamClose.goingAway)
        await ta.value
        await tb.value
        _ = b
    }

    @Test func `A write that does not finish closes the socket`() async throws {
        let socket = FakeSocket(), source = FakeSource()
        socket.hangsWrites = true
        source.append(1 ... 1)
        let (_, task) = Self.start(socket: socket, source: source)
        await task.value
        #expect(socket.closeCode == StreamClose.timeout)
    }

    @Test(arguments: [(StreamPage.State.gone, StreamClose.gone), (.ended, StreamClose.gone),
                      (.purged, StreamClose.sequenceExpired)])
    func `A subscription that ends closes the socket after its last events`(_ state: StreamPage.State,
                                                                            _ code: UInt16) async {
        let socket = FakeSocket(), source = FakeSource()
        source.append(1 ... 2)
        source.state = state
        let (_, task) = Self.start(socket: socket, source: source)
        await task.value
        #expect(socket.closeCode == code)
        #expect(socket.events.map(\.seq) == [2])
    }

    @Test func `A token that stops being valid closes the socket with 4401`() async {
        let socket = FakeSocket(), source = FakeSource()
        let (_, task) = Self.start(socket: socket, source: source)
        source.tokenOK = false
        await task.value
        #expect(socket.closeCode == StreamClose.unauthorized)
    }

    @Test func `A pong never acknowledges more than was sent`() async {
        let socket = FakeSocket(), source = FakeSource()
        let (session, task) = Self.start(after: 5, socket: socket, source: source)
        await session.pong(Data("99".utf8))
        #expect(await session.ackedSeq == 5)
        await session.pong(Data("junk".utf8))
        #expect(await session.ackedSeq == 5)
        await session.close(StreamClose.goingAway)
        await task.value
    }
}
