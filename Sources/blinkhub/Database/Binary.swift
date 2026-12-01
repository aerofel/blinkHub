import Foundation
import MySQLNIO
import NIOCore

/// Bytes for `BINARY`, `VARBINARY` and `BLOB` columns. `Data` is not `MySQLDataConvertible`, so the MySQL encoder would
/// write it through `Codable` (as JSON); this wrapper sends and reads the raw bytes.
struct Binary: Codable, Sendable, Hashable, MySQLDataConvertible {
    var data: Data

    init(_ data: Data) { self.data = data }

    init?(mysqlData: MySQLData) {
        guard var buffer = mysqlData.buffer else { return nil }
        data = buffer.readData(length: buffer.readableBytes) ?? Data()
    }

    var mysqlData: MySQLData? {
        MySQLData(type: .blob, format: .binary, buffer: ByteBuffer(bytes: data))
    }

    /// Codable form (only used outside MySQL, for example in logs or JSON): base64.
    init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let d = Data(base64Encoded: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not base64"))
        }
        data = d
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(data.base64EncodedString())
    }
}
