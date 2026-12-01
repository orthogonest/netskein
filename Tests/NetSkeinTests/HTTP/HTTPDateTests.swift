import Foundation
import NIOHTTP1
import Testing

@testable import NetSkein

struct HTTPDateTests {
    @Test("HTTPDateTests: RFC 9110 §5.6.7 parses the three HTTP date formats")
    func testFormats() {
        let expected = Date(timeIntervalSince1970: 784_111_777)

        #expect(HTTPDate.parse("Sun, 06 Nov 1994 08:49:37 GMT") == expected)
        #expect(HTTPDate.parse("Sunday, 06-Nov-94 08:49:37 GMT") == expected)
        #expect(HTTPDate.parse("Sun Nov  6 08:49:37 1994") == expected)
    }

    @Test("HTTPDateTests: rejects values that are not HTTP dates")
    func testInvalid() {
        #expect(HTTPDate.parse("0") == nil)
        #expect(HTTPDate.parse("") == nil)
        #expect(HTTPDate.parse("2026-10-31T10:00:00Z") == nil)
        #expect(HTTPDate.parse("-1") == nil)
        #expect(HTTPDate.parse("Sunday, 99-Foo-94 08:49:37 GMT") == nil)
    }

    @Test(
        "HTTPDateTests: RFC 9110 §5.6.7 reads a two-digit year within 50 years ahead as the future",
        arguments: [
            ("94", 1994), ("90", 1990), ("76", 2076), ("60", 2060), ("26", 2026), ("00", 2000),
        ]
    )
    func testTwoDigitYear(twoDigits: String, year: Int) {
        // 2026-12-01 12:00 UTC: 2076-11-06 is within 50 years ahead, 2090 is not
        let now = Date(timeIntervalSince1970: 1_796_126_400)
        let expected = testUTCDate(year, 11, 6, 8).addingTimeInterval(49 * 60 + 37)

        let parsed = HTTPDate.parse("Sunday, 06-Nov-\(twoDigits) 08:49:37 GMT", now: now)

        #expect(parsed == expected)
    }
}

extension HTTPDateTests {
    @Test("HTTPDateTests: RFC 9110 §5.6.7 writes the IMF-fixdate format, which parses back")
    func testString() {
        let date = Date(timeIntervalSince1970: 784_111_777)

        #expect(HTTPDate.string(from: date) == "Sun, 06 Nov 1994 08:49:37 GMT")
        #expect(HTTPDate.parse(HTTPDate.string(from: date)) == date)
    }

    @Test("HTTPDateTests: RFC 9110 §6.6.1 adds a Date only when there is none")
    func testAddDateIfMissing() {
        let received = Date(timeIntervalSince1970: 784_111_777)

        var missing = HTTPHeaders()
        missing.addDateIfMissing(received: received)
        #expect(missing.first(name: "Date") == "Sun, 06 Nov 1994 08:49:37 GMT")

        var present: HTTPHeaders = ["Date": "Mon, 07 Nov 1994 08:49:37 GMT"]
        present.addDateIfMissing(received: received)
        #expect(present["Date"] == ["Mon, 07 Nov 1994 08:49:37 GMT"])
    }
}
