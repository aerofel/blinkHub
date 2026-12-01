import Fluent
import Foundation

/// One row of `product`, the envelope of every served item (plan §5.4). Writes go through `ProductWriter`; this model
/// is for reads and tests.
final class ProductModel: Model, @unchecked Sendable {
    static let schema = "product"

    @ID(custom: "id", generatedBy: .database) var id: UInt64?
    @Field(key: "kind") var kind: String
    @Field(key: "source_id") var sourceID: UInt16
    @Field(key: "natural_key") var naturalKey: String
    @OptionalField(key: "location_icao") var locationICAO: String?
    @Field(key: "raw") var raw: String
    @Field(key: "raw_sha256") var rawSHA256: Binary
    @OptionalField(key: "issued_at") var issuedAt: Date?
    @OptionalField(key: "valid_from") var validFrom: Date?
    @OptionalField(key: "valid_to") var validTo: Date?
    @Field(key: "status") var status: String
    @OptionalField(key: "ended_at") var endedAt: Date?
    @OptionalField(key: "superseded_by") var supersededBy: UInt64?
    @Field(key: "is_test") var isTest: Bool
    /// JSON text.
    @Field(key: "attrs") var attrs: String
    /// GeoJSON geometry as JSON text, `[lon, lat]` order.
    @OptionalField(key: "geometry") var geometry: String?
    @OptionalField(key: "bbox_min_lat") var bboxMinLat: Double?
    @OptionalField(key: "bbox_max_lat") var bboxMaxLat: Double?
    @OptionalField(key: "bbox_min_lon") var bboxMinLon: Double?
    @OptionalField(key: "bbox_max_lon") var bboxMaxLon: Double?
    @Field(key: "bbox_wraps") var bboxWraps: Bool
    @OptionalField(key: "first_run_id") var firstRunID: UInt64?
    @OptionalField(key: "last_run_id") var lastRunID: UInt64?
    @Field(key: "fetched_at") var fetchedAt: Date
    @Field(key: "last_seen_at") var lastSeenAt: Date
    @Field(key: "change_seq") var changeSeq: UInt64

    init() {}
}
