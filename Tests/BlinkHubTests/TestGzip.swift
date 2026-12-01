import CZlib
import Foundation

/// gzip for the tests (the server only inflates), so that fixtures can be changed in a test and served gzipped.
enum TestGzip {
    static func compress(_ input: Data) -> Data {
        var stream = z_stream()
        precondition(deflateInit2_(&stream, 9, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, zlibVersion(),
                                   Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { deflateEnd(&stream) }
        var source = [UInt8](input)
        let capacity = Int(deflateBound(&stream, uLong(source.count))) + 64
        var output = [UInt8](repeating: 0, count: capacity)
        let total = source.count
        let produced = source.withUnsafeMutableBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                stream.next_in = inBuf.baseAddress
                stream.avail_in = uInt(total)
                stream.next_out = outBuf.baseAddress
                stream.avail_out = uInt(capacity)
                precondition(deflate(&stream, Z_FINISH) == Z_STREAM_END)
                return capacity - Int(stream.avail_out)
            }
        }
        return Data(output[0 ..< produced])
    }
}
