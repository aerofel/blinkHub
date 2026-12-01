import Foundation

/// A small CBOR reader (RFC 8949) for the App Attest objects, ported from the Offto server. It reads only what Apple
/// sends: unsigned and negative integers, byte and text strings, arrays, maps, true, false and null, all with definite
/// lengths. Everything else (indefinite lengths, tags, floats, more than 8 levels, more than 64 KB, bytes left over, a
/// key twice in one map) throws: the input comes from the network, so a doubt is a refusal, never a guess.
public enum MiniCBOR: Hashable, Sendable {
    case unsigned(UInt64)
    /// The value is -1 - n (CBOR major type 1).
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([MiniCBOR])
    case map([MiniCBOR: MiniCBOR])
    case bool(Bool)
    case null

    public enum Problem: Error, Equatable, Sendable {
        case tooLarge, tooDeep, truncated, unsupported, badText, duplicateKey, trailingBytes
    }

    public static let maxBytes = 64 * 1024
    public static let maxDepth = 8

    public static func decode(_ d: Data) throws(Problem) -> MiniCBOR {
        guard d.count <= maxBytes else { throw Problem.tooLarge }
        var reader = Reader(bytes: [UInt8](d))
        let value = try reader.item(depth: 1)
        guard reader.offset == reader.bytes.count else { throw Problem.trailingBytes }
        return value
    }

    /// The value under a text key of a map (nil when this is not a map or the key is absent).
    public subscript(key: String) -> MiniCBOR? {
        guard case .map(let m) = self else { return nil }
        return m[.text(key)]
    }

    public var bytesValue: Data? { if case .bytes(let b) = self { b } else { nil } }
    public var textValue: String? { if case .text(let t) = self { t } else { nil } }
    public var arrayValue: [MiniCBOR]? { if case .array(let a) = self { a } else { nil } }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func take(_ n: Int) throws(Problem) -> ArraySlice<UInt8> {
            guard n >= 0, n <= bytes.count - offset else { throw Problem.truncated }
            defer { offset += n }
            return bytes[offset ..< offset + n]
        }

        /// The argument of a head: the value itself below 24, else 1, 2, 4 or 8 bytes big-endian after it.
        mutating func argument(_ info: UInt8) throws(Problem) -> UInt64 {
            switch info {
            case 0 ..< 24:
                return UInt64(info)
            case 24, 25, 26, 27:
                let size = 1 << Int(info - 24)
                return try take(size).reduce(0) { $0 << 8 | UInt64($1) }
            default:
                // 28-30 are reserved, 31 is an indefinite length.
                throw Problem.unsupported
            }
        }

        /// A length that must fit in what is left (so a forged length cannot make us allocate gigabytes).
        mutating func length(_ info: UInt8) throws(Problem) -> Int {
            let n = try argument(info)
            guard n <= UInt64(bytes.count - offset) else { throw Problem.truncated }
            return Int(n)
        }

        mutating func item(depth: Int) throws(Problem) -> MiniCBOR {
            guard depth <= MiniCBOR.maxDepth else { throw Problem.tooDeep }
            guard let head = try take(1).first else { throw Problem.truncated }
            let major = head >> 5, info = head & 0x1f
            switch major {
            case 0:
                return .unsigned(try argument(info))
            case 1:
                return .negative(try argument(info))
            case 2:
                return .bytes(Data(try take(try length(info))))
            case 3:
                guard let s = String(bytes: try take(try length(info)), encoding: .utf8) else { throw Problem.badText }
                return .text(s)
            case 4:
                let n = try length(info)
                var items: [MiniCBOR] = []
                items.reserveCapacity(n)
                for _ in 0 ..< n { items.append(try item(depth: depth + 1)) }
                return .array(items)
            case 5:
                let n = try length(info)
                var m: [MiniCBOR: MiniCBOR] = [:]
                for _ in 0 ..< n {
                    let k = try item(depth: depth + 1)
                    let v = try item(depth: depth + 1)
                    guard m.updateValue(v, forKey: k) == nil else { throw Problem.duplicateKey }
                }
                return .map(m)
            case 7:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                default: throw Problem.unsupported  // undefined, simple values, floats, break
                }
            default:
                throw Problem.unsupported  // 6 = tags
            }
        }
    }
}
