import CBrotli
import Foundation

/// Brotli with the system library (plan §21 task 1): the snapshot bundles are compressed once at quality 11, which
/// Apache's on-the-fly quality 5 cannot afford.
enum Brotli {
    enum Failure: Error, Equatable {
        case encoderFailed
        case corrupt
        case tooLarge
    }

    /// One-shot compression. `window` is log2 of the sliding window (22 = 4 MB, the library default).
    static func compress(_ input: Data, quality: Int32 = 11, window: Int32 = 22) throws(Failure) -> Data {
        var size = BrotliEncoderMaxCompressedSize(input.count)
        guard size > 0 else { throw .encoderFailed }
        var output = [UInt8](repeating: 0, count: size)
        let ok = input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int32 in
            output.withUnsafeMutableBufferPointer { dst in
                BrotliEncoderCompress(quality, window, BROTLI_MODE_TEXT, input.count,
                                      src.bindMemory(to: UInt8.self).baseAddress, &size, dst.baseAddress)
            }
        }
        guard ok == BROTLI_TRUE else { throw .encoderFailed }
        return Data(output.prefix(size))
    }

    /// Streaming decompression, refusing more than `maxBytes` of output (tests and diagnostics).
    static func decompress(_ input: Data, maxBytes: Int = 64 << 20) throws(Failure) -> Data {
        guard let state = BrotliDecoderCreateInstance(nil, nil, nil) else { throw .corrupt }
        defer { BrotliDecoderDestroyInstance(state) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let source = [UInt8](input)
        var result = BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT
        source.withUnsafeBufferPointer { inBuf in
            var availableIn = inBuf.count
            var nextIn = inBuf.baseAddress
            repeat {
                var availableOut = buffer.count
                buffer.withUnsafeMutableBufferPointer { outBuf in
                    var nextOut = outBuf.baseAddress
                    result = BrotliDecoderDecompressStream(state, &availableIn, &nextIn, &availableOut, &nextOut, nil)
                }
                output.append(contentsOf: buffer.prefix(buffer.count - availableOut))
            } while result == BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT && output.count <= maxBytes
        }
        guard output.count <= maxBytes else { throw .tooLarge }
        guard result == BROTLI_DECODER_RESULT_SUCCESS else { throw .corrupt }
        return output
    }
}
