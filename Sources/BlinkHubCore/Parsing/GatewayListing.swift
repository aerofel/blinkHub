import Foundation

/// One file of a NOAA/NWS gateway directory listing (`/data/raw/fv/`, `/data/raw/fk/`).
public struct GatewayFile: Sendable, Equatable {
    /// `fvau04.adrm..txt`
    public var name: String
    /// `FVAU04`
    public var header: String
    /// `ADRM`
    public var issuer: String
    /// The listing's modification time (minute resolution, UTC).
    public var modified: Date

    public init(name: String, header: String, issuer: String, modified: Date) {
        self.name = name
        self.header = header
        self.issuer = issuer
        self.modified = modified
    }
}

/// Reads the Apache directory index of the gateway (plan §17 task 2).
public enum GatewayListing {
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// Every `<a href="name">…</a></td><td …>01-Dec-2026 23:40` entry whose name starts with a WMO header and issuer
    /// (`fvau04.adrm.…txt`).
    public static func parse(_ html: String) -> [GatewayFile] {
        html.matches(of: #/<a href="(([a-z]{4}\d{2})\.([a-z]{4})\.[a-z0-9.]*txt)">[^<]*</a></td><td[^>]*>\s*(\d{2})-([A-Za-z]{3})-(\d{4}) (\d{2}):(\d{2})/#)
            .compactMap { m in
                guard let month = months.firstIndex(of: String(m.5)),
                      let date = ReportTime.full(year: Int(m.6)!, month: month + 1, day: Int(m.4)!, hour: Int(m.7)!,
                                                 minute: Int(m.8)!)
                else { return nil }
                return GatewayFile(name: String(m.1), header: m.2.uppercased(), issuer: m.3.uppercased(), modified: date)
            }
    }

    /// The most recently modified file of each header and issuer (a header can exist twice, once as an AWIPS copy).
    /// Ties go to the shorter name, the plain file. Sorted by name.
    public static func latestPerHeader(_ files: [GatewayFile]) -> [GatewayFile] {
        var best: [String: GatewayFile] = [:]
        for f in files {
            let key = "\(f.header).\(f.issuer)"
            if let b = best[key], b.modified > f.modified || (b.modified == f.modified && b.name.count <= f.name.count) {
                continue
            }
            best[key] = f
        }
        return best.values.sorted { $0.name < $1.name }
    }
}
