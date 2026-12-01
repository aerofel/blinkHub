import BlinkHubCore
import Foundation
import Testing

struct NotamParserTests {
    static func time(_ s: String) -> Date { ISOTime.parse(s)! }

    @Test func `A NOTAMN with every item parses`() throws {
        let n = try ICAONotam.parse("""
            C0354/02 NOTAMR C0283/02
            Q) VOMF/QCOAH/IV/BO/E/000/999/1139N09244E005
            A) VOPB B) 0212241000 C) 0303260730 EST
            D) BTN 0100-0730 DAILY
            E) HRS OF SER:
            TWR 123.5/118.1 MHZ
            F) GND G) FL245
            """)
        #expect(n.id == NotamDesignator(series: "C", number: 354, year: 2002))
        #expect(n.action == .replace)
        #expect(n.reference == NotamDesignator(series: "C", number: 283, year: 2002))
        let q = try #require(n.q)
        #expect(q.fir == "VOMF" && q.code == "QCOAH" && q.traffic == "IV" && q.purpose == "BO" && q.scope == "E")
        #expect(q.lowerFL == 0 && q.upperFL == 999 && q.radiusNM == 5)
        #expect(abs(q.lat! - 11.65) < 1e-9 && abs(q.lon! - 92.733333) < 1e-5)
        #expect(n.locations == ["VOPB"])
        #expect(n.validFrom == Self.time("2002-12-24T10:00:00Z"))
        #expect(n.validTo == Self.time("2003-03-26T07:30:00Z"))
        #expect(n.isEstimatedEnd && !n.isPermanent)
        #expect(n.schedule == "BTN 0100-0730 DAILY")
        #expect(n.text == "HRS OF SER:\nTWR 123.5/118.1 MHZ")
        #expect(n.lowerLimit == "GND" && n.upperLimit == "FL245")
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var text: String
        var check: @Sendable (ICAONotam) -> Bool
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(name: "two-letter series keeps both letters", text: "VA0967/26 NOTAMN\nQ) VABF/QMRLC/IV/NBO/A/000/999/\nA) VABB B) 2612010000 C) 2612020000\nE) RWY CLSD") {
            $0.id == NotamDesignator(series: "VA", number: 967, year: 2026) && $0.id.designator == "VA0967/26"
        },
        Case(name: "NOTAMC has no item C", text: "K1338/26 NOTAMC K0938/26\r\nQ)RJJJ/QXXXX/IV/M/A/000/999/3426N13255E005\r\nA)RJOA B)2604301618\r\nE)REF AIP PAGE GEN 4.1-14") {
            $0.action == .cancel && $0.reference?.designator == "K0938/26" && $0.validTo == nil && !$0.isPermanent
                && $0.locations == ["RJOA"] && $0.text == "REF AIP PAGE GEN 4.1-14"
        },
        Case(name: "item E containing C) and 1) is not cut", text: "K1338/26 NOTAMN\nQ)RJJJ/QXXXX/IV/M/A/000/999/\nA)RJOA B)2604301618 C)2605011618\nE)GEN4.1 CHARGES\n1) JET AIRCRAFT\nC) CHARGES IN PROPORTION") {
            $0.text == "GEN4.1 CHARGES\n1) JET AIRCRAFT\nC) CHARGES IN PROPORTION" && $0.validTo != nil
        },
        Case(name: "PERM end", text: "A1437/22 NOTAMN\nQ) NFFF/QMTXX/IV/NBO/A /000/999/2201S16613E005\nA) NWWW B) 2212231008 C) PERM\nE) TEXT") {
            $0.isPermanent && $0.validTo == nil && $0.q?.scope == "A" && $0.q!.lat! < 0
        },
        Case(name: "UFN end is permanent", text: "A0258/10 NOTAMN A) KZNY PART 1 OF 2 B) 1003121253 C) UFN E)\nQXXXX TEXT") {
            $0.isPermanent && $0.locations == ["KZNY"] && $0.q == nil
        },
        Case(name: "one-line text with EST glued to the time", text: "M1239/26 NOTAMN Q) DGFC/QKKKK/IV/NBO/A/000/999/4025N00404W999 A) EDXJ B) 2604010800 C) 2605010800EST E) CHECKLIST") {
            $0.isEstimatedEnd && $0.q?.radiusNM == 999 && $0.q!.lon! < 0 && $0.text == "CHECKLIST"
        },
        Case(name: "provider header and enclosing parenthesis", text: "250346 AYPMYNYX\r\nNOTAM REPLACED BY A0240/26\r\nORIGINAL NOTAM\r\n(A0226/26 NOTAMN\r\nQ)AYPM/QOBCE/IV/M/AE/000/999/\r\nA)AYMR B)2603022000 C)2607310800 EST\r\nE)CRANE (TEMPO) ERECTED)") {
            $0.id.designator == "A0226/26" && $0.action == .new && $0.text == "CRANE (TEMPO) ERECTED" && $0.isEstimatedEnd
        },
        Case(name: "several item A locations", text: "G1471/14 NOTAMN\nQ) LTXX/QANLT/I /NBO/E /000/999/3839N03512E471\nA) LTAA LTBB B) 1404080000 C) PERM\nE) TEXT") {
            $0.locations == ["LTAA", "LTBB"] && $0.q?.fir == "LTXX" && $0.q?.traffic == "I"
        },
        Case(name: "empty Q-line fields", text: "A2387/26 NOTAMN\nQ) KZAB/QFFAK///A/000/999/3326N11200W005\nA) KPHX B) 2611092318 C) PERM\nE) SVC TEST") {
            $0.q?.traffic == nil && $0.q?.purpose == nil && $0.q?.scope == "A"
        },
        Case(name: "F) inside a long text is not a limit", text: "B0001/26 NOTAMN\nQ) LFFF/QWULW/IV/BO/W/000/050/\nA) LFFF B) 2612010000 C) 2612020000\nE) SEE ITEMS\nF) THIS LINE IS A LONG SENTENCE IN THE TEXT AND NOT A LOWER LIMIT AT ALL") {
            $0.lowerLimit == nil && $0.text!.hasSuffix("AT ALL")
        },
    ]

    @Test(arguments: cases)
    func `Edge cases parse`(_ c: Case) throws {
        #expect(c.check(try ICAONotam.parse(c.text)))
    }

    @Test func `A text without a number line is refused`() {
        #expect(throws: ICAONotam.Failure.noNumberLine) {
            try ICAONotam.parse("SWUU1460 UUBC 11270650\n(SNOWTAM 1460\nA)UUBC B)11270650")
        }
    }

    @Test(arguments: ["A1437/22", "VA0967/26", "B1/26"])
    func `Designators round-trip`(_ text: String) throws {
        let d = try #require(NotamDesignator(text))
        #expect(NotamDesignator(d.designator) == d)
    }

    @Test(arguments: ["1437/22", "ABC1437/22", "A14370/22", "A1437/2", "A1437-22"])
    func `Malformed designators are refused`(_ text: String) {
        #expect(NotamDesignator(text) == nil)
    }

    // MARK: Provider GeoJSON

    @Test func `Every recorded full-load feature parses or is rejected with a reason`() throws {
        let report = try NMSGeoJSON.parseFullLoad(try Fixture.data("nms/full-load.json"))
        #expect(report.records.count + report.rejects.count == 63)
        #expect(Set(report.rejects.map(\.reason)).isSubset(of: [NMSNotamRecord.Reject.snowtam.rawValue,
                                                                NMSNotamRecord.Reject.noText.rawValue]))
        #expect(report.rejects.count <= 2)
        for r in report.records {
            #expect(isICAO(r.location))
            #expect(r.raw.contains(r.id.designator))
            #expect(r.validTo.map { $0 >= r.validFrom } ?? true)
        }
        let nwww = report.records.filter { $0.location == "NWWW" }
        #expect(nwww.count == 21)
        // The text wins over the structured fields; the provider's fields fill the gaps.
        let perm = try #require(report.records.first { $0.id.designator == "A1437/22" && $0.location == "NWWW" })
        #expect(perm.isPermanent && perm.validTo == nil && perm.fir == "NFFF" && perm.q.code == "QMTXX")
    }

    @Test func `The delta envelope gives cancellations and references`() throws {
        let report = try NMSGeoJSON.parseQuery(try Fixture.data("nms/delta.json"))
        #expect(report.rejects.map(\.reason) == [NMSNotamRecord.Reject.snowtam.rawValue])
        let cancel = try #require(report.records.first { $0.id.designator == "N1444/26" })
        #expect(cancel.action == .cancel && cancel.reference?.designator == "N1333/26")
        let cancelled = try #require(report.records.first { $0.id.designator == "N1333/26" })
        #expect(cancelled.cancelledAt == ISOTime.parse("2026-12-01T08:28:00Z"))
        // One feature per location: the same designator twice, at two locations, with two provider ids.
        let split = report.records.filter { $0.id.designator == "A0099/26" }
        #expect(Set(split.map(\.location)) == ["UKBV", "UKDV"])
        #expect(Set(split.map(\.upstreamID)).count == 2)
    }

    @Test func `A Failure envelope throws with the provider message`() {
        let body = Data(#"{"status":"Failure","errors":[{"code":"400","message":"bad lastUpdatedDate"}]}"#.utf8)
        #expect(throws: NMSGeoJSON.Failure.failure("bad lastUpdatedDate")) { try NMSGeoJSON.parseQuery(body) }
        #expect(throws: NMSGeoJSON.Failure.notJSON) { try NMSGeoJSON.parseQuery(Data("<html>".utf8)) }
    }

    @Test func `A malformed feature is rejected alone`() throws {
        let good = String(decoding: try Fixture.data("nms/full-load.json"), as: UTF8.self)
        let body = "[{\"type\":\"Feature\",\"properties\":42}," + good.dropFirst()
        let report = try NMSGeoJSON.parseFullLoad(Data(body.utf8))
        #expect(report.rejects.first == .init(index: 1, reason: "malformed feature"))
        #expect(report.records.count >= 60)
    }

    @Test func `The footprint is the polygons, else the Q-line circle`() throws {
        let report = try NMSGeoJSON.parseFullLoad(try Fixture.data("nms/full-load.json"))
        let withPolygon = try #require(report.records.first { !($0.geometry?.polygonRings.isEmpty ?? true) })
        let box = try #require(withPolygon.boundingBox)
        for p in withPolygon.geometry!.polygonRings.flatMap({ $0 }) { #expect(box.contains(p)) }
        let circle = try #require(report.records.first { $0.location == "NWWW" && $0.q.radiusNM == 5 })
        let c = try #require(circle.boundingBox)
        #expect(abs((c.maxLat - c.minLat) - 10.0 / 60) < 1e-9)
    }
}
