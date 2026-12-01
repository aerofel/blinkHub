import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One TAF of the AWC cache file `tafs.cache.xml`.
public struct AWCTaf: Sendable, Equatable {
    public var station: String
    public var raw: String
    public var issuedAt: Date
    public var validFrom: Date
    public var validTo: Date
    public var isAmended: Bool
    public var isCorrected: Bool
    public var isCancelled: Bool
    public var lat: Double?
    public var lon: Double?
    /// Worst forecast values over all groups (for significance only).
    public var minVisibilityM: Int?
    public var minCeilingFt: Int?
}

/// SAX parser of `tafs.cache.xml` (`<response><data><TAF>…</TAF>…</data></response>`).
public enum AWCTafXML {
    public static func parse(_ data: Data) throws -> ParseReport<AWCTaf> {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        if !parser.parse() {
            throw ParseError.malformedDocument(parser.parserError.map { "\($0)" } ?? "XML error")
        }
        // Linux Foundation's XMLParser returns true for a truncated document; require a closed root element.
        guard delegate.sawRoot, delegate.depth == 0 else {
            throw ParseError.malformedDocument("truncated XML document")
        }
        return delegate.report
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var report = ParseReport<AWCTaf>()
        var fields: [String: String] = [:]
        var text = ""
        var inTAF = false
        var inForecast = false
        var count = 0
        var minVisibility: Int?
        var minCeiling: Int?
        var depth = 0
        var sawRoot = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            depth += 1
            sawRoot = true
            text = ""
            switch name {
            case "TAF":
                inTAF = true
                fields = [:]
                minVisibility = nil
                minCeiling = nil
            case "forecast":
                inForecast = true
            case "sky_condition" where inForecast:
                if let cover = attributes["sky_cover"], ["BKN", "OVC", "OVX"].contains(cover),
                   let base = attributes["cloud_base_ft_agl"].flatMap({ Int($0) }) {
                    minCeiling = min(minCeiling ?? base, base)
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            text += String(decoding: block, as: UTF8.self)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            depth -= 1
            guard inTAF else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "TAF":
                inTAF = false
                count += 1
                finishTAF()
            case "forecast":
                inForecast = false
            case "visibility_statute_mi" where inForecast:
                if let m = AWCMetarCSV.statuteMilesToMetres(value) { minVisibility = min(minVisibility ?? m, m) }
            case "vert_vis_ft" where inForecast:
                if let ft = Int(value) { minCeiling = min(minCeiling ?? ft, ft) }
            default:
                if !inForecast, !value.isEmpty { fields[name] = value }
            }
            text = ""
        }

        func finishTAF() {
            guard let raw = fields["raw_text"] else {
                report.rejects.append(.init(index: count, reason: "no raw_text"))
                return
            }
            guard let station = fields["station_id"], isICAO(station) else {
                report.rejects.append(.init(index: count, reason: "bad station_id"))
                return
            }
            guard let issued = fields["issue_time"].flatMap(ISOTime.parse),
                  let from = fields["valid_time_from"].flatMap(ISOTime.parse),
                  let to = fields["valid_time_to"].flatMap(ISOTime.parse)
            else {
                report.rejects.append(.init(index: count, reason: "bad issue or validity time"))
                return
            }
            let flags = ReportFlags.taf(raw)
            let remarks = fields["remarks"]?.split(separator: " ") ?? []
            report.records.append(AWCTaf(
                station: station,
                raw: raw,
                issuedAt: issued,
                validFrom: from,
                validTo: to,
                isAmended: flags.isAmended || remarks.contains("AMD"),
                isCorrected: flags.isCorrected || remarks.contains("COR"),
                isCancelled: flags.isCancelled,
                lat: fields["latitude"].flatMap(Double.init),
                lon: fields["longitude"].flatMap(Double.init),
                minVisibilityM: minVisibility,
                minCeilingFt: minCeiling))
        }
    }
}
