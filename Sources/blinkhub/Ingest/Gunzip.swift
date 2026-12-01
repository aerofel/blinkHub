import CZlib
import Foundation

/// Inflates a gzip file with the system zlib. A truncated or corrupt stream throws; so does an output larger than
/// `maxBytes` (protection against a decompression bomb).
enum Gunzip {
    enum Failure: Error, Equatable {
        case corrupt(Int32)
        case truncated
        case tooLarge
    }

    static func inflate(_ input: Data, maxBytes: Int = 64 << 20) throws(Failure) -> Data {
        var stream = z_stream()
        // 15 window bits + 16: expect a gzip header.
        guard inflateInit2_(&stream, 15 + 16, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure.corrupt(Z_VERSION_ERROR)
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunk = 256 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        var status: Int32 = Z_OK
        var source = [UInt8](input)
        let total = source.count
        try source.withUnsafeMutableBufferPointer { (inBuf) throws(Failure) in
            stream.next_in = inBuf.baseAddress
            stream.avail_in = uInt(total)
            repeat {
                let produced = try buffer.withUnsafeMutableBufferPointer { (outBuf) throws(Failure) -> Int in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = CZlib.inflate(&stream, Z_NO_FLUSH)
                    switch status {
                    case Z_OK, Z_STREAM_END: break
                    case Z_BUF_ERROR: throw Failure.truncated  // no progress possible: input ended early
                    default: throw Failure.corrupt(status)
                    }
                    return chunk - Int(stream.avail_out)
                }
                output.append(contentsOf: buffer[0 ..< produced])
                if output.count > maxBytes { throw Failure.tooLarge }
                if status != Z_STREAM_END, stream.avail_in == 0, produced < chunk { throw Failure.truncated }
            } while status != Z_STREAM_END
        }
        return output
    }
}
