import Foundation

/// One bulletin of the AWC cache file `sigmets.cache.json` (international and US domestic SIGMETs).
public struct AWCSigmet: Sendable, Equatable {
    public var issuer: String?          // icaoId: the issuing office
    public var fir: String
    public var firName: String?
    public var series: String
    public var hazard: String?
    public var qualifier: String?
    public var observed: Bool?          // OBS vs FCST
    public var baseFt: Int?
    public var topFt: Int?
    public var issuedAt: Date?
    public var validFrom: Date
    public var validTo: Date
    public var direction: String?
    public var speed: String?
    public var change: String?
    /// One ring per area, as published (closed or not), longitudes normalised.
    public var rings: [[GeoPoint]]
    public var raw: String
}

/// One area of a SIGMET, mapped to the contract's fields.
public struct SigmetAreaRecord: Sendable, Equatable {
    public var wireID: String           // <fir>-<series>-<validFrom epoch>-<area letter>
    public var areaIndex: Int
    public var sigmet: AWCSigmet
    public var phenomenon: String
    public var movement: String?
    /// Open ring, `[lat, lon]` order happens on the wire; nil when the area cannot be drawn.
    public var polygon: GeoPolygon?
    public var undrawn: String?
    /// The series this bulletin cancels (`CNL SIGMET <series>`), when it is a cancellation.
    public var cancelsSeries: String?
}

public enum AWCSigmetJSON {
    public static func parse(_ data: Data) throws -> ParseReport<AWCSigmet> {
        let items: [Lenient<Item>]
        do {
            items = try JSONDecoder().decode([Lenient<Item>].self, from: data)
        } catch {
            throw ParseError.malformedDocument("not a JSON array of SIGMETs")
        }
        var report = ParseReport<AWCSigmet>()
        for (n, item) in items.enumerated() {
            switch item.result {
            case .failure(let reason):
                report.rejects.append(.init(index: n + 1, reason: reason.text))
            case .success(let i):
                guard let fir = i.firId?.trimmingCharacters(in: .whitespaces), !fir.isEmpty, fir.count <= 4 else {
                    report.rejects.append(.init(index: n + 1, reason: "no firId"))
                    continue
                }
                guard let series = i.seriesId?.value.trimmingCharacters(in: .whitespaces), !series.isEmpty else {
                    report.rejects.append(.init(index: n + 1, reason: "no seriesId"))
                    continue
                }
                guard let from = i.validTimeFrom, let to = i.validTimeTo, to >= from else {
                    report.rejects.append(.init(index: n + 1, reason: "bad validity"))
                    continue
                }
                guard let raw = i.rawSigmet, !raw.isEmpty else {
                    report.rejects.append(.init(index: n + 1, reason: "no rawSigmet"))
                    continue
                }
                report.records.append(AWCSigmet(
                    issuer: i.icaoId,
                    fir: fir,
                    firName: i.firName,
                    series: series,
                    hazard: i.hazard.flatMap { $0.isEmpty ? nil : $0 },
                    qualifier: i.qualifier.flatMap { $0.isEmpty ? nil : $0 },
                    observed: i.sigmetType.map { $0 == "OBS" },
                    baseFt: i.base?.intValue,
                    topFt: i.top?.intValue,
                    issuedAt: i.issueTime.flatMap(ISOTime.parse),
                    validFrom: Date(timeIntervalSince1970: TimeInterval(from)),
                    validTo: Date(timeIntervalSince1970: TimeInterval(to)),
                    direction: i.dir?.value,
                    speed: i.spd?.value,
                    change: i.chng?.value,
                    rings: i.coords?.rings ?? [],
                    raw: raw))
            }
        }
        return report
    }

    /// Splits a bulletin into its areas and maps each to the contract's fields (plan §3.1).
    public static func areas(of s: AWCSigmet) -> [SigmetAreaRecord] { areas(of: s, areaPrefix: "") }

    /// `areaPrefix` goes before the area letter of the wire id (`g` for gateway copies: `…-ga`, so they never take
    /// the id of the AWC copy of the same SIGMET).
    public static func areas(of s: AWCSigmet, areaPrefix: String) -> [SigmetAreaRecord] {
        let cancels = cancelledSeries(in: s.raw)
        let phenomenon = [s.qualifier, s.hazard].compactMap { $0 }.joined(separator: " ")
        let movement = movementText(direction: s.direction, speed: s.speed, change: s.change)
        let polygons = s.rings.map { GeoPolygon(ring: $0) }.filter { Set($0.ring).count >= 3 }
        let baseID = "\(s.fir)-\(s.series.filter { !$0.isWhitespace })-\(Int(s.validFrom.timeIntervalSince1970))"
        if polygons.isEmpty {
            return [SigmetAreaRecord(wireID: "\(baseID)-\(areaPrefix)a", areaIndex: 0, sigmet: s,
                                     phenomenon: phenomenon.isEmpty ? (cancels != nil ? "CNL" : "UNK") : phenomenon,
                                     movement: movement, polygon: nil, undrawn: undrawnText(s.raw),
                                     cancelsSeries: cancels)]
        }
        return polygons.enumerated().map { n, polygon in
            SigmetAreaRecord(wireID: "\(baseID)-\(areaPrefix)\(areaLetter(n))", areaIndex: n, sigmet: s,
                             phenomenon: phenomenon.isEmpty ? "UNK" : phenomenon, movement: movement,
                             polygon: polygon, undrawn: nil, cancelsSeries: cancels)
        }
    }

    /// `a`…`z`, then `aa`, `ab`, … (more than 26 areas has never been seen, but must not collide).
    static func areaLetter(_ n: Int) -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz")
        return n < 26 ? String(letters[n]) : String(letters[n / 26 - 1]) + String(letters[n % 26])
    }

    /// `MOV NW 10KT NC`, `STNR NC`, or nil when the feed says nothing.
    static func movementText(direction: String?, speed: String?, change: String?) -> String? {
        var parts: [String] = []
        let dir = direction?.trimmingCharacters(in: .whitespaces) ?? ""
        let spd = speed?.trimmingCharacters(in: .whitespaces) ?? ""
        if dir == "-" || (spd == "0" && !dir.isEmpty) {
            parts.append("STNR")
        } else if !dir.isEmpty {
            if let deg = Int(dir) {
                parts.append(spd.isEmpty ? "MOV \(String(format: "%03d", deg))" : "MOV \(String(format: "%03d", deg)) \(spd)KT")
            } else {
                parts.append(spd.isEmpty ? "MOV \(dir)" : "MOV \(dir) \(spd)KT")
            }
        }
        if let c = change?.trimmingCharacters(in: .whitespaces), !c.isEmpty { parts.append(c) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The series named by `CNL SIGMET <series>` in the raw text, if any.
    public static func cancelledSeries(in raw: String) -> String? {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let i = tokens.indices.first(where: {
            tokens[$0] == "CNL" && $0 + 2 < tokens.count && tokens[$0 + 1] == "SIGMET"
        }) else { return nil }
        let series = tokens[i + 2].trimmingCharacters(in: CharacterSet(charactersIn: "=."))
        return series.isEmpty ? nil : series
    }

    /// The location text for an area without coordinates: the bulletin after its two header lines.
    static func undrawnText(_ raw: String) -> String {
        let lines = raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let body = lines.dropFirst(min(2, max(0, lines.count - 1))).joined(separator: " ")
        return String(body.prefix(400))
    }

    // MARK: - Upstream shape

    struct Item: Decodable {
        var icaoId: String?
        var firId: String?
        var firName: String?
        var issueTime: String?
        var validTimeFrom: Int?
        var validTimeTo: Int?
        var sigmetType: String?
        var seriesId: Flexible?
        var hazard: String?
        var qualifier: String?
        var base: Flexible?
        var top: Flexible?
        var coords: Coords?
        var dir: Flexible?
        var spd: Flexible?
        var chng: Flexible?
        var rawSigmet: String?
    }

    /// `coords` is one ring (`[{lat, lon}]`) for `AREA` and a list of rings for `AREAS`.
    struct Coords: Decodable {
        var rings: [[GeoPoint]]

        struct Point: Decodable {
            var lat: Double
            var lon: Double
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() {
                rings = []
            } else if let ring = try? c.decode([Point].self) {
                rings = ring.isEmpty ? [] : [ring.map { GeoPoint(lat: $0.lat, lon: $0.lon) }]
            } else {
                rings = try c.decode([[Point]].self).map { $0.map { GeoPoint(lat: $0.lat, lon: $0.lon) } }
            }
        }
    }
}

/// A JSON scalar that may arrive as a string or a number.
struct Flexible: Decodable, Sendable {
    var value: String

    var intValue: Int? { Int(value) ?? Double(value).map { Int($0) } }

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            value = s
        } else if let i = try? c.decode(Int.self) {
            value = String(i)
        } else {
            value = String(try c.decode(Double.self))
        }
    }
}

/// Decodes one element of an array without failing the whole array.
struct Lenient<T: Decodable & Sendable>: Decodable, Sendable {
    struct Reason: Error, Sendable { var text: String }
    var result: Result<T, Reason>

    init(from decoder: any Decoder) throws {
        do {
            result = .success(try T(from: decoder))
        } catch {
            result = .failure(Reason(text: "undecodable record: \(error)".prefix(200).description))
        }
    }
}

extension AWCSigmetJSON.Item: Sendable {}
extension AWCSigmetJSON.Coords: Sendable {}
