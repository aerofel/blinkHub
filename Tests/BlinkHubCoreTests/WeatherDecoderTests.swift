import BlinkHubCore
import Foundation
import Testing

/// The METAR and TAF decoders (seeded from starLOG) and the one-line summaries. Reports are real ones from NOAA on
/// 2026-12-02, plus classic edge cases.
struct WeatherDecoderTests {
    static let reference = ISOTime.parse("2026-12-02T05:10:00Z")!

    static func metar(_ raw: String) throws -> DecodedMetar {
        try #require(WeatherTextDecoder.metar(raw: raw, reference: reference))
    }

    static func taf(_ raw: String) throws -> DecodedTaf {
        try #require(WeatherTextDecoder.taf(raw: raw, reference: reference))
    }

    static func time(_ text: String) -> Date { ISOTime.parse(text)! }

    // MARK: - METAR

    @Test func `Nadi: layers, temperature, QNH and a NOSIG trend`() throws {
        let m = try Self.metar("METAR NFFN 020500Z 31008KT 9999 SCT028 BKN048 29/23 Q1012 NOSIG")
        #expect(m.station == "NFFN")
        #expect(m.observedAt == Self.time("2026-12-02T05:00:00Z"))
        #expect(m.weather.windFromDeg == 310 && m.weather.windKt == 8 && m.weather.gustKt == nil)
        #expect(m.weather.visibilityM == 9999)
        #expect(m.weather.layers == [CloudLayer(cover: "SCT", baseFt: 2800), CloudLayer(cover: "BKN", baseFt: 4800)])
        #expect(m.weather.ceiling == .value(4800))
        #expect(m.temperatureC == 29 && m.dewpointC == 23)
        #expect(m.qnhHPa == 1012)
        #expect(m.trend == "NOSIG")
        #expect(!m.isAuto && !m.isSpeci && !m.isCorrected)
    }

    @Test func `Noumea AUTO with unknown cloud types and a TEMPO trend`() throws {
        let m = try Self.metar("""
            METAR NWWW 020230Z AUTO 14017KT 9000 -RA FEW013/// SCT026/// BKN035/// ///TCU 24/23 Q1015 \
            TEMPO 15020G30KT 4000 SHRA BKN012 FEW015CB
            """)
        #expect(m.isAuto)
        #expect(m.weather.phenomena == ["-RA"])
        #expect(m.weather.layers.map(\.cover) == ["FEW", "SCT", "BKN"])
        #expect(m.weather.layers.allSatisfy { $0.type == nil })
        #expect(m.weather.ceiling == .value(3500))
        #expect(m.weather.visibilityM == 9000)
        #expect(m.trend == "TEMPO 15020G30KT 4000 SHRA BKN012 FEW015CB")
        // The trend's lower cloud is not the observation's ceiling.
        #expect(m.weather.ceilingFt == 3500)
    }

    @Test func `Auckland NCD and Sydney CAVOK`() throws {
        let auckland = try Self.metar("METAR NZAA 020230Z AUTO 22018KT 9999 NCD 19/09 Q1020")
        #expect(auckland.weather.ceiling == .cleared)
        #expect(auckland.weather.layers.isEmpty)
        let sydney = try Self.metar("METAR YSSY 020500Z 03022KT CAVOK 30/17 Q1012")
        #expect(sydney.weather.cavok)
        #expect(sydney.weather.visibilityM == 9999)
        #expect(sydney.temperatureC == 30)
    }

    @Test func `A US METAR: statute miles, altimeter in inches, negative dew point, remarks`() throws {
        let m = try Self.metar("METAR KJFK 020451Z 32008KT 1 1/2SM BR OVC008 06/M04 A3012 RMK AO2 SLP199 T00561039")
        #expect(m.weather.visibilityM == 2414)
        #expect(m.weather.phenomena == ["BR"])
        #expect(m.weather.ceiling == .value(800))
        #expect(m.temperatureC == 6 && m.dewpointC == -4)
        #expect(m.altimeterInHg == 30.12)
        #expect(m.qnhHPa == 1020)
        #expect(m.remarks == "AO2 SLP199 T00561039")
        #expect(m.trend == nil)
    }

    @Test func `RVR groups in metres and feet`() throws {
        let m = try Self.metar("""
            METAR EGLL 020520Z 24004KT 0300 R27L/0450V0600U R27R/P2000N R09/1200FT/D FG VV001 08/08 Q1018 NOSIG
            """)
        #expect(m.rvr == [
            RunwayVisualRange(runway: "27L", metres: 450, maxMetres: 600, tendency: "U"),
            RunwayVisualRange(runway: "27R", metres: 2000, bound: "P", tendency: "N"),
            RunwayVisualRange(runway: "09", metres: 366, tendency: "D"),
        ])
        #expect(m.weather.ceiling == .value(100))
        #expect(m.weather.layers == [CloudLayer(cover: "VV", baseFt: 100)])
        #expect(m.weather.visibilityM == 300)
    }

    @Test func `COR, SPECI, MPS wind and an unreadable vertical visibility`() throws {
        let m = try Self.metar("SPECI COR UUEE 020500Z 27005MPS 0800 +SN VV/// M05/M06 Q0998=")
        #expect(m.isSpeci && m.isCorrected)
        #expect(m.weather.windKt == 10)
        #expect(m.weather.ceiling == .unknown)
        #expect(m.temperatureC == -5 && m.dewpointC == -6)
        #expect(!m.raw.hasSuffix("="))
    }

    @Test(arguments: ["METAR NFFN 020500Z NIL", "METAR NFFN 0205Z 31008KT", "METAR XX 020500Z 31008KT", ""])
    func `NIL and malformed METARs decode to nil`(_ raw: String) {
        #expect(WeatherTextDecoder.metar(raw: raw, reference: Self.reference) == nil)
    }

    // MARK: - TAF

    @Test func `Noumea: PROB on its own line before TEMPO, BECMG, and the worst values`() throws {
        let t = try Self.taf("""
            TAF NWWW 012300Z 0200/0224 15020KT 9999 FEW018 BKN045
              PROB40
              TEMPO 0200/0207 15020G30KT 4000 SHRA BKN012 FEW015CB
              BECMG 0208/0210 08006KT
              PROB30
              TEMPO 0215/0224 4000 SHRA BKN014 FEW015CB
            """)
        #expect(t.station == "NWWW")
        #expect(t.issuedAt == Self.time("2026-12-01T23:00:00Z"))
        #expect(t.validFrom == Self.time("2026-12-02T00:00:00Z"))
        #expect(t.validTo == Self.time("2026-12-03T00:00:00Z"))
        #expect(t.groups.map(\.kind) == [.base, .probTempo(40), .becmg, .probTempo(30)])
        #expect(t.groups[1].weather.gustKt == 30)
        let all = t.worst(from: t.validFrom, to: t.validTo)
        #expect(all.ceilingFt == 1200 && all.visibilityM == 4000)
        let afternoon = t.worst(from: Self.time("2026-12-02T08:00:00Z"), to: Self.time("2026-12-02T14:00:00Z"))
        #expect(afternoon.ceilingFt == 4500 && afternoon.visibilityM == 9999)
    }

    @Test func `Sydney FM groups end at the next FM`() throws {
        let t = try Self.taf("""
            TAF YSSY 020213Z 0203/0306 04018KT CAVOK FM021000 03012KT CAVOK FM021500 33005KT CAVOK \
            FM022100 32010KT CAVOK FM030200 03014KT CAVOK
            """)
        #expect(t.groups.count == 5)
        #expect(t.groups[1].from == Self.time("2026-12-02T10:00:00Z"))
        #expect(t.groups[1].to == Self.time("2026-12-02T15:00:00Z"))
        #expect(t.groups[4].to == t.validTo)
        #expect(t.worst(from: t.validFrom, to: t.validTo).ceilingFt == nil)
    }

    @Test func `AMD and COR are kept apart; CNL and NIL`() throws {
        let amended = try Self.taf("TAF AMD NFFN 020300Z 0203/0224 30012KT 9999 FEW030")
        #expect(amended.isAmended && !amended.isCorrected)
        let corrected = try Self.taf("TAF COR NZAA 020201Z 0203/0306 22020KT 9999 FEW050")
        #expect(corrected.isCorrected && !corrected.isAmended)
        let cancelled = try Self.taf("TAF AMD NZAA 020400Z 0203/0306 CNL")
        #expect(cancelled.isCancelled && cancelled.groups.isEmpty)
        #expect(WeatherTextDecoder.taf(raw: "TAF NZAA 020400Z NIL", reference: Self.reference) == nil)
    }

    // MARK: - Summaries

    @Test func `METAR summary: sky, weather, wind, visibility, temperatures, QNH arrow`() throws {
        let m = try Self.metar("METAR NWWW 020330Z AUTO 15014KT 9999 -RA FEW009 SCT036 BKN044 24/23 Q1015")
        #expect(WeatherSummary.metar(m) == "FEW009 SCT036 BKN044 · -RA · 150/14KT · vis 10 km+ · 24/23 · Q1015 ▲")
        let jfk = try Self.metar("METAR KJFK 020451Z 00000KT 10SM CLR 06/M04 A2992")
        #expect(WeatherSummary.metar(jfk) == "no cloud · calm · vis 10 km+ · 6/-4 · A29.92")
        let cavok = try Self.metar("METAR YSSY 020500Z 03022G35KT CAVOK 30/17 Q1001")
        #expect(WeatherSummary.metar(cavok) == "CAVOK · 030/22G35KT · 30/17 · Q1001 ▼▼")
    }

    @Test func `TAF summary: validity and worst values`() throws {
        let t = try Self.taf("TAF NFFN 012312Z 0200/0224 30012KT 9999 FEW030 SCT050 TEMPO 0203/0206 3000 SHRA BKN008")
        #expect(WeatherSummary.taf(t) == "valid 02/00Z–03/00Z · worst ceiling 800 ft · worst vis 3000 m · base FEW030 SCT050")
    }
}
