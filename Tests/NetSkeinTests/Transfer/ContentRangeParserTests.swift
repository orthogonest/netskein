import Foundation
import Testing

@testable import NetSkein

struct ContentRangeParserTests {
}

// MARK: - Range

extension ContentRangeParserTests {
    @Test("ContentRangeParserTests: Verifies parseRange reads the range and total")
    func testParseRange() {
        #expect(
            ContentRangeParser.parseRange(from: "bytes 200-1000/67589")
                == ContentRange(first: 200, last: 1000, total: 67589)
        )
        #expect(
            ContentRangeParser.parseRange(from: "bytes 0-0/1")
                == ContentRange(first: 0, last: 0, total: 1)
        )
        // An unknown total is allowed, and the unit ignores case
        #expect(
            ContentRangeParser.parseRange(from: "Bytes 5-9/*")
                == ContentRange(first: 5, last: 9, total: nil)
        )
        // The largest total that fits in an Int64
        #expect(
            ContentRangeParser.parseRange(from: "bytes 0-10/\(Int64.max)")
                == ContentRange(first: 0, last: 10, total: Int64.max)
        )
        // Spaces around the numbers are tolerated
        #expect(
            ContentRangeParser.parseRange(from: "bytes 0-10/ 42000 ")
                == ContentRange(first: 0, last: 10, total: 42000)
        )
    }

    @Test(
        "ContentRangeParserTests: Verifies parseRange rejects values that are not a byte range",
        arguments: [
            "", "bytes", "bytes */5000", "items 0-9/10", "0-9/10", "bytes 0-9", "bytes 0-9/10/11",
            "bytes 0/10", "bytes 0-9-1/10", "bytes a-9/10", "bytes 0-b/10", "bytes -9/10",
            "bytes 0-/10", "bytes 9-0/10", "bytes 0-9/9", "bytes 0-9/5", "bytes 0-9/x",
            "bytes 0-9/", "bytes 0-9/999999999999999999999999999999",
        ]
    )
    func testParseRangeRejects(header: String) {
        #expect(ContentRangeParser.parseRange(from: header) == nil)
    }

    @Test("ContentRangeParserTests: Verifies parseRange returns nil without a header")
    func testParseRangeNil() {
        #expect(ContentRangeParser.parseRange(from: nil) == nil)
    }
}
