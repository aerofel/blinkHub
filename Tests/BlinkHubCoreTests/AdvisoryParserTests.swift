import BlinkHubCore
import Foundation
import Testing

/// The advisory text parser and the gateway listing, on the live files of both gateway directories (recorded on
/// 2026-12-02) and on hand-made variants.
struct AdvisoryParserTests {
    static let reference = ISOTime.parse("2026-12-02T05:10:00Z")!

    static func names(_ dir: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: Fixture.root.appendingPathComponent("tg/\(dir)").path))
            ?? []).filter { $0.hasSuffix(".txt") }.sorted()
    }

    static let allFiles = names("fv").map { "fv/\($0)" } + names("fk").map { "fk/\($0)" }

    static func text(_ path: String) throws -> String {
        String(decoding: try Fixture.data("tg/\(path)"), as: UTF8.self)
    }

    static func bulletin(_ path: String) throws -> AdvisoryBulletin {
        guard case .advisory(let b) = try AdvisoryText.parse(try text(path), reference: reference) else {
            throw ParseError.malformedDocument("not an advisory")
        }
        return b
    }

    static func time(_ text: String) -> Date { ISOTime.parse(text)! }

    @Test func `The fixture set covers both directories`() {
        #expect(Self.names("fv").count >= 60)
        #expect(Self.names("fk").count >= 30)
    }

    @Test(arguments: allFiles)
    func `Every gateway file parses or is recognised as something else`(_ path: String) throws {
        switch try AdvisoryText.parse(try Self.text(path), reference: Self.reference) {
        case .advisory(let b):
            #expect(b.kind == (path.hasPrefix("fv") ? .vaa : .tca))
            #expect(!b.subject.isEmpty)
            #expect(!b.centre.isEmpty)
            #expect(b.header == path.split(separator: "/")[1].prefix(6).uppercased())
            #expect(b.validTo > b.issuedAt)
            for area in b.areas {
                if let polygon = area.polygon { #expect(polygon.count >= 3) }
            }
        case .notAdvisory:
            // A second part of a long bulletin, an extended advisory, an exercise trailer, a wind forecast, a
            // cyclone outlook.
            #expect(["fv/fvxx01.egrr.par.t2.txt", "fv/fvxx11.egrr..txt", "fv/fvxx05.egrr..txt", "fv/fvxx01.sabm..txt",
                     "fk/fkps20.nffn..txt"].contains(path))
        }
    }

    @Test func `A Darwin VAA with four polygons and continuation lines`() throws {
        let b = try Self.bulletin("fv/fvau02.adrm..txt")
        #expect(b.kind == .vaa)
        #expect(b.wireID == "ADRM-FVAU02-20261202T0435Z")
        #expect(b.centre == "DARWIN")
        #expect(b.subject == "SEMERU 263300")
        #expect(b.advisoryNumber == "2026/1373")
        #expect(b.issuedAt == Self.time("2026-12-02T04:35:00Z"))
        #expect(b.position == GeoPoint(lat: -(8 + 6.0 / 60), lon: 112 + 55.0 / 60))
        #expect(b.region == "INDONESIA")
        #expect(b.areas.map(\.step) == ["obs", "+6", "+12", "+18"])
        #expect(b.areas.map(\.validAt) == ["2026-12-02T04:10:00Z", "2026-12-02T10:10:00Z", "2026-12-02T16:10:00Z",
                                           "2026-12-02T22:10:00Z"].map(Self.time))
        #expect(b.areas.allSatisfy { $0.baseFL == 0 && $0.topFL == 150 })
        #expect(b.areas[0].polygon?.count == 5)
        #expect(b.areas[0].polygon?.first == [-8.1667, 112.9833])
        #expect(b.areas[0].movement == "W 05KT")
        #expect(b.nextAt == Self.time("2026-12-02T10:35:00Z"))
        #expect(!b.isFinal && !b.isTest)
        #expect(b.validTo == Self.time("2026-12-02T22:10:00Z"))
        #expect(b.remarks?.hasPrefix("VA NOT IDENTIFIABLE ON LATEST SATELLITE IMAGERY") == true)
    }

    @Test func `A final VAA keeps the wind-only observation and ends at its last forecast time`() throws {
        let b = try Self.bulletin("fv/fvau04.adrm..txt")
        #expect(b.isFinal)
        #expect(b.nextAt == nil)
        #expect(b.areas[0].polygon == nil)
        #expect(b.areas[0].topFL == 80)
        #expect(b.areas[1].text == "02/0850Z NOT AVBL")
        #expect(b.validTo == Self.time("2026-12-02T20:50:00Z"))
    }

    @Test func `Washington's blank lines and dashes at line starts`() throws {
        let b = try Self.bulletin("fv/fvxx20.knes..txt")
        #expect(b.centre == "WASHINGTON")
        #expect(b.areas.count == 4)
        #expect(b.areas.allSatisfy { $0.polygon?.count == 4 })
        #expect(b.areas[0].movement == "SW 5KT")
        #expect(b.nextAt != nil)
    }

    @Test(arguments: [
        ("fv/fvps01.nzkl..txt", "TEST"), ("fv/fvcn01.cwao..txt", "TEST"), ("fv/fvxx01.egrr..txt", "EXER"),
        ("fv/fvxx04.lfpw..txt", "EXER"), ("fk/fkau05.adrm..txt", "TEST"), ("fk/fkpz21.knhc.tca.pz1.txt", "TEST"),
    ])
    func `Test and exercise messages are flagged`(_ path: String, _ status: String) throws {
        let b = try Self.bulletin(path)
        #expect(b.status == status)
        #expect(b.isTest)
    }

    @Test func `A VAAC user message is flagged, its zero position dropped`() throws {
        let b = try Self.bulletin("fv/fvag02.sabm..txt")
        #expect(b.isTest)
        #expect(b.position == nil)
    }

    @Test func `A Tokyo TCA with a CB polygon and aligned columns`() throws {
        let b = try Self.bulletin("fk/fkpq30.rjtd..txt")
        #expect(b.kind == .tca)
        #expect(b.centre == "TOKYO")
        #expect(b.subject == "CEMPAKA")
        #expect(b.position == GeoPoint(lat: 28 + 50.0 / 60, lon: 149.5))
        #expect(b.areas.count == 1)
        #expect(b.areas[0].topFL == 540)
        #expect(b.areas[0].polygon?.count == 4)
        #expect(b.movement == "ENE 25KT")
        #expect(b.intensityChange == "WKN")
        #expect(b.pressureHPa == 980)
        #expect(b.maxWindKt == 65)
        #expect(b.track.map(\.step) == ["+6", "+12", "+18", "+24"])
        #expect(b.track[0].position == [29.8333, 152.6667])
        #expect(b.track[0].maxWindKt == 60)
        #expect(b.track[3].validAt == Self.time("2026-11-12T06:00:00Z"))
        #expect(b.nextAt == Self.time("2026-11-11T12:00:00Z"))
        #expect(b.validTo == Self.time("2026-11-12T06:00:00Z"))
    }

    @Test func `A Nadi TCA with an indicator as centre, a CB radius and times without Z`() throws {
        let b = try Self.bulletin("fk/fkps01.nffn..txt")
        #expect(b.centre == "NADI")
        #expect(b.subject == "XAVIER")
        #expect(b.areas.first?.radiusNM == 250)
        #expect(b.areas.first?.topFL == 500)
        #expect(b.track.count == 4)
        #expect(b.track[0].validAt == Self.time("2026-11-22T06:00:00Z"))
        #expect(b.track[0].position == [-12.1, -167.4])
        #expect(b.isFinal)
    }

    @Test func `A Miami TCA after its preamble, with three-hour steps`() throws {
        let b = try Self.bulletin("fk/fknt25.knhc.tca.nt5.txt")
        #expect(b.centre == "MIAMI")
        #expect(b.subject == "JOSEPHINE")
        #expect(b.track.map(\.step) == ["+3", "+6", "+9", "+15", "+21", "+27"])
        #expect(b.maxWindKt == 55)
        #expect(b.pressureHPa == 988)
        #expect(b.validTo == Self.time("2026-10-24T00:00:00Z"))
    }

    @Test func `New Delhi's NR and PSN labels, and two labels on one line elsewhere`() throws {
        let delhi = try Self.bulletin("fk/fkin20.vidp..txt")
        #expect(delhi.advisoryNumber == "18")
        #expect(delhi.position == GeoPoint(lat: 19.6, lon: 84.9))
        #expect(delhi.track.count == 2)
        #expect(delhi.track[1].maxWindKt == 15)
        let honolulu = try Self.bulletin("fk/fkpa21.phfo.tca.pa1.txt")
        #expect(honolulu.maxWindKt == nil)
        #expect(honolulu.track.isEmpty)
        #expect(honolulu.centre == "HONOLULU")
    }

    @Test func `A regional cyclone outlook is not an advisory`() throws {
        #expect(try AdvisoryText.parse(try Self.text("fk/fkps20.nffn..txt"), reference: Self.reference)
            == .notAdvisory(header: "FKPS20"))
    }

    @Test func `A text without a WMO header is rejected`() {
        #expect(throws: AdvisoryText.Failure.noHeader) {
            try AdvisoryText.parse("VA ADVISORY\nDTG: 20261201/0203Z", reference: Self.reference)
        }
    }

    @Test func `Several ash layers in one step, CRLF line ends and a DTG without slash`() throws {
        let text = """
            FVAU09 ADRM 020600\r
            VA ADVISORY\r
            DTG: 202612020600Z\r
            VAAC: DARWIN\r
            VOLCANO: LEWOTOLOK 264230\r
            PSN: S0816 E12330\r
            ADVISORY NR: 2026/5\r
            EST VA DTG: 02/0540Z\r
            EST VA CLD: SFC/FL100 S0810 E12320 - S0820 E12340 - S0830 E12320 MOV W 10KT\r
            FL100/FL250 S0800 E12300 - S0805 E12330 - S0820 E12300 MOV SW 20KT\r
            FCST VA CLD +6HR: 02/1140Z NO VA EXP\r
            RMK: DTG: IN REMARKS IS NOT A LABEL.\r
            NXT ADVISORY: NO LATER THAN 20261202/1200Z=\r

            """
        guard case .advisory(let b) = try AdvisoryText.parse(text, reference: Self.reference) else {
            Issue.record("not an advisory")
            return
        }
        #expect(b.issuedAt == Self.time("2026-12-02T06:00:00Z"))
        #expect(b.areas.count == 3)
        #expect(b.areas[0].baseFL == 0 && b.areas[0].topFL == 100 && b.areas[0].movement == "W 10KT")
        #expect(b.areas[1].baseFL == 100 && b.areas[1].topFL == 250 && b.areas[1].movement == "SW 20KT")
        #expect(b.areas[0].validAt == Self.time("2026-12-02T05:40:00Z"))
        #expect(b.areas[2].polygon == nil)
        #expect(b.remarks == "DTG: IN REMARKS IS NOT A LABEL.")
        #expect(b.nextAt == Self.time("2026-12-02T12:00:00Z"))
        #expect(!b.raw.contains("\r"))
        // Only one forecast at +6 h: validity falls back to issue + 18 h.
        #expect(b.validTo == Self.time("2026-12-03T00:00:00Z"))
    }

    @Test(arguments: [
        ("N0247 E12524", GeoPoint(lat: 2 + 47.0 / 60, lon: 125 + 24.0 / 60)),
        ("S1154 W16654", GeoPoint(lat: -(11 + 54.0 / 60), lon: -(166 + 54.0 / 60))),
        ("N02 E125", GeoPoint(lat: 2, lon: 125)),
        ("S0806E11255", GeoPoint(lat: -(8 + 6.0 / 60), lon: 112 + 55.0 / 60)),
    ])
    func `Coordinate forms`(_ text: String, _ expected: GeoPoint) {
        #expect(AdvisoryText.coordinates(text) == [expected])
    }

    @Test(arguments: ["N5639 E161021", "N9100 E00000", "S0860 E10000", "N//// W/////"])
    func `Impossible coordinates are skipped`(_ text: String) {
        #expect(AdvisoryText.coordinates(text).isEmpty)
    }

    // MARK: - Listing

    @Test func `The directory listings give every file with its time`() throws {
        let fv = GatewayListing.parse(String(decoding: try Fixture.data("tg/fv-listing.html"), as: UTF8.self))
        let fk = GatewayListing.parse(String(decoding: try Fixture.data("tg/fk-listing.html"), as: UTF8.self))
        #expect(fv.count == Self.names("fv").count)
        #expect(fk.count == Self.names("fk").count)
        let darwin = try #require(fv.first { $0.name == "fvau04.adrm..txt" })
        #expect(darwin.header == "FVAU04" && darwin.issuer == "ADRM")
        #expect(darwin.modified == Self.time("2026-12-02T03:05:00Z"))
    }

    @Test func `The latest file of a header wins over its AWIPS copy`() throws {
        let fv = GatewayListing.parse(String(decoding: try Fixture.data("tg/fv-listing.html"), as: UTF8.self))
        let latest = GatewayListing.latestPerHeader(fv)
        #expect(latest.filter { $0.header == "FVAK21" && $0.issuer == "PAWU" }.map(\.name) == ["fvak21.pawu..txt"])
        #expect(latest.filter { $0.header == "FVFE01" }.map(\.name) == ["fvfe01.rjtd..txt"])
        #expect(Set(latest.map { "\($0.header).\($0.issuer)" }).count == latest.count)
    }
}
