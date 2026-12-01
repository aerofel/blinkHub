import BlinkHubCore
import Foundation
import Testing

struct AWCParserTests {
    // MARK: METAR

    @Test func `Every recorded METAR parses or is reported with a reason`() throws {
        let data = try Fixture.data("awc/metars.cache.csv")
        let report = try AWCMetarCSV.parse(data)
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n").count - 1
        #expect(report.records.count + report.rejects.count == rows)
        #expect(report.records.count > 250)
        #expect(report.rejects.allSatisfy { !$0.reason.isEmpty })
        let noumea = try #require(report.records.first { $0.station == "NWWW" })
        #expect(noumea.raw.hasPrefix("METAR NWWW") || noumea.raw.hasPrefix("NWWW"))
    }

    @Test func `Malformed METAR rows are rejected without aborting the file`() throws {
        let report = try AWCMetarCSV.parse(try Fixture.data("awc/metars-edge.csv"))
        #expect(report.records.map(\.station) == ["NWWW", "KXYZ", "YBCS"])
        #expect(report.rejects.map(\.index) == [3, 4, 5])
        let cor = report.records[0]
        #expect(cor.isCorrected)
        #expect(cor.visibilityM == 9656)  // "6+" statute miles
        #expect(cor.observedAt == ISOTime.parse("2026-12-01T07:00:00Z"))
        #expect(report.records[1].raw.hasSuffix("RMK AO2, TEST \"Q\""))
        let speci = report.records[2]
        #expect(speci.reportType == "SPECI")
        #expect(speci.ceilingFt == 800)
        #expect(speci.qnhHPa == 1011.2)  // 29.86 inHg
    }

    // MARK: TAF

    @Test func `Every recorded TAF parses with its validity`() throws {
        let report = try AWCTafXML.parse(try Fixture.data("awc/tafs.cache.xml"))
        #expect(report.records.count == 64)
        #expect(report.rejects.isEmpty)
        #expect(report.records.allSatisfy { $0.validTo > $0.validFrom })
        let amended = try #require(report.records.first { $0.station == "YCIN" })
        #expect(amended.isAmended)
        #expect(!amended.isCancelled)
        #expect(amended.minCeilingFt == 700)
    }

    @Test func `A TAF document that is not XML throws`() {
        #expect(throws: ParseError.self) {
            try AWCTafXML.parse(Data("<response><data><TAF>".utf8))
        }
    }

    // MARK: SIGMET

    @Test func `Every recorded SIGMET parses into open rings within -180 to 180`() throws {
        let report = try AWCSigmetJSON.parse(try Fixture.data("awc/sigmets.cache.json"))
        #expect(report.records.count == 58)
        #expect(report.rejects.isEmpty)
        let areas = report.records.flatMap(AWCSigmetJSON.areas(of:))
        for area in areas {
            if let polygon = area.polygon {
                #expect(polygon.ring.first != polygon.ring.last)
                #expect(polygon.ring.allSatisfy { (-180 ... 180).contains($0.lon) && (-90 ... 90).contains($0.lat) })
            }
        }
        #expect(Set(areas.map(\.wireID)).count == areas.count)
        // The Nadi SIGMET has two areas, split at the antimeridian upstream (one point published as 182.7°E).
        let nadi = areas.filter { $0.sigmet.fir == "NFFF" }
        #expect(nadi.map(\.wireID) == ["NFFF-03-1796106960-a", "NFFF-03-1796106960-b"])
        #expect(nadi[0].phenomenon == "EMBD TS")
        #expect(nadi[0].movement == "MOV WSW 5KT NC" || nadi[0].movement == "MOV WSW 05KT NC")
        #expect(nadi[1].polygon?.ring.contains { $0.lon < -177 } == true)
    }

    @Test func `Hand-made SIGMET edge cases`() throws {
        let report = try AWCSigmetJSON.parse(try Fixture.data("awc/sigmets-edge.json"))
        #expect(report.records.count == 3)
        #expect(report.rejects.map(\.index) == [4, 5])
        let areas = report.records.flatMap(AWCSigmetJSON.areas(of:))
        let cancel = try #require(areas.first { $0.sigmet.fir == "NFFF" })
        #expect(cancel.cancelsSeries == "03")
        #expect(cancel.polygon == nil)
        let undrawn = try #require(areas.first { $0.sigmet.fir == "NTTT" })
        #expect(undrawn.polygon == nil)
        #expect(undrawn.undrawn?.contains("N OF S10") == true)
        #expect(undrawn.movement == "STNR NC")
        let wrap = try #require(areas.first { $0.sigmet.fir == "NZZO" })
        #expect(wrap.polygon?.ring.count == 4)
        #expect(wrap.polygon?.boundingBox?.wraps == true)
        #expect(wrap.sigmet.baseFt == 30000 && wrap.sigmet.topFt == 40000)
    }

    @Test(arguments: [
        ("WSFJ01 NFFN 010730\nNFFF SIGMET 04 VALID 010730/011036 NFFN-\nNFFF NADI FIR CNL SIGMET 03 010636/011036=", "03"),
        ("YBBB SIGMET R03 VALID 010800/011000 YPRM- YBBB BRISBANE FIR CNL SIGMET R02 010600/011000=", "R02"),
        ("WAAF SIGMET 03 VALID 010203/010803 WAAA- WAAF UJUNG PANDANG FIR VA ERUPTION", nil),
    ] as [(String, String?)])
    func `Cancelled series is read from the raw text`(_ raw: String, _ series: String?) {
        #expect(AWCSigmetJSON.cancelledSeries(in: raw) == series)
    }

    // MARK: Stations

    @Test func `Stations with an ICAO indicator are kept`() throws {
        let report = try AWCStationsJSON.parse(try Fixture.data("awc/stations.cache.json"))
        #expect(report.rejects.isEmpty)
        let noumea = try #require(report.records.first { $0.icao == "NWWW" })
        #expect(noumea.hasMetar)
        #expect(report.records.allSatisfy { isICAO($0.icao) })
    }

    // MARK: Helpers

    @Test(arguments: [
        ("METAR NWWW 010700Z COR 12010KT 9999 FEW020 27/20 Q1012", ReportFlags(isCorrected: true)),
        ("SPECI CYET 010713Z AUTO 05006KT 2 1/2SM -SN OVC011", ReportFlags(isSpeci: true, isAuto: true)),
        ("KJFK 010651Z 31012KT 10SM FEW250 04/M07 A3012 RMK AO2", ReportFlags()),
    ])
    func `METAR flags come from the raw text`(_ raw: String, _ flags: ReportFlags) {
        #expect(ReportFlags.metar(raw) == flags)
    }

    @Test(arguments: [
        ("TAF AMD YCIN 010712Z 0107/0120 31014KT CAVOK", ReportFlags(isAmended: true)),
        ("TAF COR NZAA 010500Z 0106/0212 24010KT 9999", ReportFlags(isCorrected: true)),
        ("TAF AMD NWWW 010700Z 0107/0207 CNL", ReportFlags(isAmended: true, isCancelled: true)),
        ("TAF NFFN 010500Z 0106/0212 09010KT 9999 FEW020", ReportFlags()),
    ])
    func `TAF flags come from the raw text`(_ raw: String, _ flags: ReportFlags) {
        #expect(ReportFlags.taf(raw) == flags)
    }

    @Test(arguments: [
        ("a,b,c\n1,2,3\n", [["a", "b", "c"], ["1", "2", "3"]]),
        ("\"x, y\",z\r\n", [["x, y", "z"]]),
        ("\"he said \"\"hi\"\"\",2", [["he said \"hi\"", "2"]]),
        ("\"line\nbreak\",1\n", [["line\nbreak", "1"]]),
        ("a,,c", [["a", "", "c"]]),
    ])
    func `CSV follows RFC 4180`(_ text: String, _ rows: [[String]]) {
        #expect(CSVReader.rows(text) == rows)
    }

    @Test(arguments: ["2026-12-01T07:13:00.000Z", "2026-12-01T07:13:00Z", "2024-02-29T23:59:59.5Z"])
    func `ISO times parse`(_ text: String) throws {
        let date = try #require(ISOTime.parse(text))
        #expect(ISOTime.format(date) == String(text.prefix(19)) + "Z")
    }

    @Test(arguments: ["2026-13-01T00:00:00Z", "2026-12-01 07:13", "", "2026-12-01T07:13:00+01:00"])
    func `Malformed ISO times are refused`(_ text: String) {
        #expect(ISOTime.parse(text) == nil)
    }
}
