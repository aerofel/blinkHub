import BlinkHubCore
import Foundation
import Testing

/// SIGMET bulletins from the gateway (plan §21 task 7), read into the AWC feed's shape.
struct SigmetTextTests {
    /// 2026-12-03T03:00:00Z, shortly after the fixtures were recorded.
    static let reference = Date(timeIntervalSince1970: 1_796_266_800)

    static func parse(_ name: String) throws -> SigmetText.Result {
        let text = String(decoding: try Fixture.data("gateway-sigmet/\(name)"), as: UTF8.self)
        return try SigmetText.parse(text, reference: reference)
    }

    static func sigmet(_ name: String) throws -> AWCSigmet {
        guard case .sigmet(let s) = try parse(name) else {
            Issue.record("\(name) is not a SIGMET")
            throw CancellationError()
        }
        return s
    }

    static func time(_ text: String) -> Date { ISOTime.parse(text)! }

    @Test func `A polygon SIGMET with levels in feet, movement and change`() throws {
        let s = try Self.sigmet("wsau21.ymmc..txt")
        #expect(s.fir == "YMMM")
        #expect(s.firName == "MELBOURNE FIR")
        #expect(s.series == "K05")
        #expect(s.issuer == "YMMC")
        #expect(s.qualifier == "SEV" && s.hazard == "ICE")
        #expect(s.observed == false)
        #expect(s.validFrom == Self.time("2026-12-03T03:12:00Z"))
        #expect(s.validTo == Self.time("2026-12-03T07:12:00Z"))
        #expect(s.issuedAt == Self.time("2026-12-03T02:45:00Z"))
        #expect(s.baseFt == 6000 && s.topFt == 19000)
        #expect(s.direction == "E" && s.speed == "40" && s.change == "WKN")
        #expect(s.rings.count == 1 && s.rings[0].count == 4)
        #expect(s.raw.hasPrefix("WSAU21 YMMC 030245\nYMMM SIGMET K05 VALID"))

        let areas = AWCSigmetJSON.areas(of: s, areaPrefix: "g")
        #expect(areas.map(\.wireID) == ["YMMM-K05-\(Int(s.validFrom.timeIntervalSince1970))-ga"])
        #expect(areas[0].phenomenon == "SEV ICE")
        #expect(areas[0].movement == "MOV E 40KT WKN")
    }

    @Test func `Coordinates without spaces, a movement with AT, a top in a CB line`() throws {
        let s = try Self.sigmet("wsmx31.mmmx..txt")
        #expect(s.fir == "MMID")
        #expect(s.series == "B1")
        #expect(s.qualifier == "EMBD" && s.hazard == "TS")
        #expect(s.topFt == 46000)
        #expect(s.direction == "NE" && s.speed == "8" && s.change == "INTSF")
        #expect(s.rings.first?.count == 16)
        #expect(s.rings.first?.first.map { abs($0.lat - 14.1667) < 0.001 && abs($0.lon + 120.05) < 0.001 } == true)
    }

    @Test func `A SIGMET without a polygon is undrawn, with its text`() throws {
        let s = try Self.sigmet("wslb31.olba..txt")
        #expect(s.fir == "OLBA" && s.series == "1")
        #expect(s.topFt == 28000 && s.baseFt == nil)
        #expect(s.rings.isEmpty)
        let area = try #require(AWCSigmetJSON.areas(of: s, areaPrefix: "g").first)
        #expect(area.polygon == nil)
        #expect(area.undrawn?.contains("NW OF OLBA FIR") == true)
    }

    @Test func `A cancellation names its series; a named US series keeps its words`() throws {
        let s = try Self.sigmet("wspn03.kkci.sig.p0c.txt")
        #expect(s.fir == "KZAK")
        #expect(s.series == "CHARLIE 9")
        #expect(!s.raw.contains("SIGP0C"))
        let area = try #require(AWCSigmetJSON.areas(of: s).first)
        #expect(area.cancelsSeries == "CHARLIE")
        #expect(area.wireID.hasPrefix("KZAK-CHARLIE9-"))
    }

    @Test func `Volcanic ash: surface to a level, stationary words absent`() throws {
        let s = try Self.sigmet("wvph31.rpll..txt")
        #expect(s.fir == "RPHI")
        #expect(s.hazard == "VA ERUPTION" && s.qualifier == nil)
        #expect(s.baseFt == 0 && s.topFt == 9000)
        #expect(s.observed == true)
    }

    @Test(arguments: ["wsus31.kkci.sig.e.txt", "wsjd20.ojam..txt"])
    func `Convective outlooks and NIL bulletins are not SIGMETs`(_ name: String) throws {
        #expect(try Self.parse(name) == .notSigmet)
    }

    @Test func `An unreadable validity is an error`() {
        #expect(throws: SigmetText.Failure.self) {
            try SigmetText.parse("WSXX01 XXXX 030000\nXXXX SIGMET 1 VALID 039999/030400 XXXX-\nTS=", reference: Self.reference)
        }
    }
}
