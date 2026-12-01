import Fluent
import Foundation

/// `metar`: one-to-one extension of a METAR product.
final class MetarModel: Model, @unchecked Sendable {
    static let schema = "metar"

    @ID(custom: "product_id", generatedBy: .user) var id: UInt64?
    @Field(key: "station") var station: String
    @Field(key: "observed_at") var observedAt: Date
    @Field(key: "report_type") var reportType: String
    @Field(key: "is_corrected") var isCorrected: Bool
    @OptionalField(key: "is_auto") var isAuto: Bool?
    @OptionalField(key: "visibility_m") var visibilityM: Int?
    @OptionalField(key: "ceiling_ft") var ceilingFt: Int?
    @OptionalField(key: "wind_dir_deg") var windDirDeg: Int?
    @OptionalField(key: "wind_kt") var windKt: Int?
    @OptionalField(key: "gust_kt") var gustKt: Int?
    @OptionalField(key: "temp_c") var tempC: Float?
    @OptionalField(key: "dewpoint_c") var dewpointC: Float?
    @OptionalField(key: "qnh_hpa") var qnhHPa: Float?

    init() {}
}

/// `taf`: one-to-one extension of a TAF product.
final class TafModel: Model, @unchecked Sendable {
    static let schema = "taf"

    @ID(custom: "product_id", generatedBy: .user) var id: UInt64?
    @Field(key: "station") var station: String
    @Field(key: "issued_at") var issuedAt: Date
    @Field(key: "valid_from") var validFrom: Date
    @Field(key: "valid_to") var validTo: Date
    @Field(key: "is_amended") var isAmended: Bool
    @Field(key: "is_corrected") var isCorrected: Bool
    @Field(key: "is_cancelled") var isCancelled: Bool
    @OptionalField(key: "min_visibility_m") var minVisibilityM: Int?
    @OptionalField(key: "min_ceiling_ft") var minCeilingFt: Int?

    init() {}
}

/// `sigmet`: one-to-one extension of a SIGMET product (one row per area).
final class SigmetModel: Model, @unchecked Sendable {
    static let schema = "sigmet"

    @ID(custom: "product_id", generatedBy: .user) var id: UInt64?
    @Field(key: "wire_id") var wireID: String
    @Field(key: "class") var sigmetClass: String
    @Field(key: "fir") var fir: String
    @OptionalField(key: "fir_name") var firName: String?
    @OptionalField(key: "issuer") var issuer: String?
    @Field(key: "series") var series: String
    @Field(key: "area_index") var areaIndex: Int
    @OptionalField(key: "hazard") var hazard: String?
    @OptionalField(key: "qualifier") var qualifier: String?
    @OptionalField(key: "observed") var observed: Bool?
    @OptionalField(key: "base_fl") var baseFL: Int?
    @OptionalField(key: "top_fl") var topFL: Int?
    @OptionalField(key: "move_dir") var moveDir: String?
    @OptionalField(key: "move_kt") var moveKt: Int?
    @OptionalField(key: "intensity") var intensity: String?
    @Field(key: "valid_from") var validFrom: Date
    @Field(key: "valid_to") var validTo: Date
    @OptionalField(key: "undrawn") var undrawn: String?
    @OptionalField(key: "cancels_series") var cancelsSeries: String?
    @OptionalField(key: "cancelled_at") var cancelledAt: Date?

    init() {}
}
