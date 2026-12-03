import BlinkHubCore
import Testing

/// `Range` and `If-Range` for bundle downloads (plan §21 task 2).
struct ByteRangeTests {
    @Test(arguments: [
        (nil, ByteRange.whole),
        ("bytes=0-99", .partial(start: 0, end: 99)),
        ("bytes=500-", .partial(start: 500, end: 999)),
        ("bytes=900-2000", .partial(start: 900, end: 999)),
        ("bytes=-100", .partial(start: 900, end: 999)),
        ("bytes=-5000", .partial(start: 0, end: 999)),
        (" bytes = 10-19 ", .whole),  // spaces inside the unit are not valid
        ("bytes=1000-", .unsatisfiable),
        ("bytes=1000-1001", .unsatisfiable),
        ("bytes=-0", .unsatisfiable),
        ("bytes=0-1,5-6", .whole),
        ("bytes=9-3", .whole),
        ("bytes=a-3", .whole),
        ("bytes=-", .whole),
        ("items=0-1", .whole),
        ("BYTES=0-0", .partial(start: 0, end: 0)),
    ] as [(String?, ByteRange)])
    func `A range resolves against a body of 1000 bytes`(_ header: String?, _ expected: ByteRange) {
        #expect(ByteRange.resolve(header, length: 1000) == expected)
    }

    @Test func `An empty body has no satisfiable range`() {
        #expect(ByteRange.resolve("bytes=0-", length: 0) == .unsatisfiable)
        #expect(ByteRange.resolve("bytes=-1", length: 0) == .unsatisfiable)
    }

    @Test func `If-Range allows the range only for the current strong tag`() {
        let tag = "\"abc\""
        #expect(ByteRange.ifRangeAllows(nil, etag: tag))
        #expect(ByteRange.ifRangeAllows("\"abc\"", etag: tag))
        #expect(!ByteRange.ifRangeAllows("\"other\"", etag: tag))
        #expect(!ByteRange.ifRangeAllows("W/\"abc\"", etag: tag))
        #expect(!ByteRange.ifRangeAllows("Thu, 03 Dec 2026 02:00:00 GMT", etag: tag))
    }
}
