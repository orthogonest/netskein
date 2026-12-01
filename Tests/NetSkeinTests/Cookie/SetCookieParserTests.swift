import Foundation
import Testing

@testable import NetSkein

struct SetCookieParserTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let url = URL(string: "https://api.example.com/v1/users")!

    private func parse(_ header: String, from url: URL? = nil) -> Cookie? {
        SetCookieParser.parse(header, from: url ?? self.url, at: now)
    }

    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(
            from: DateComponents(year: year, month: month, day: day, hour: hour)
        )!
    }
}

// MARK: - Name and Value

extension SetCookieParserTests {
    @Test("SetCookieParserTests: Verifies a bare cookie takes the host and default path")
    func testDefaults() throws {
        let cookie = try #require(parse("id=42"))

        #expect(cookie.name == "id")
        #expect(cookie.value == "42")
        #expect(cookie.domain == "api.example.com")
        #expect(cookie.isHostOnly)
        #expect(cookie.path == "/v1")
        #expect(cookie.expiresAt == nil)
        #expect(!cookie.isSecure)
        #expect(!cookie.isHTTPOnly)
        #expect(cookie.createdAt == now)
    }

    @Test("SetCookieParserTests: Verifies the value keeps every '=' after the first")
    func testValueWithEquals() throws {
        let cookie = try #require(parse("token=abc==; Path=/"))

        #expect(cookie.name == "token")
        #expect(cookie.value == "abc==")
    }

    @Test("SetCookieParserTests: Verifies spaces and tabs around the name and value are trimmed")
    func testTrimming() throws {
        let cookie = try #require(parse(" \tid \t= 42 \t; Path = /a "))

        #expect(cookie.name == "id")
        #expect(cookie.value == "42")
        #expect(cookie.path == "/a")
    }

    @Test("SetCookieParserTests: Verifies an empty value is kept")
    func testEmptyValue() throws {
        let cookie = try #require(parse("id="))

        #expect(cookie.value == "")
    }

    @Test(
        "SetCookieParserTests: Verifies a header without '=' or a name is ignored",
        arguments: ["no_equals_sign", "=value", " =value", "", "; Path=/"]
    )
    func testMalformed(header: String) {
        #expect(parse(header) == nil)
    }

    @Test("SetCookieParserTests: Verifies a URL without a host stores nothing")
    func testURLWithoutHost() {
        #expect(parse("id=1", from: URL(string: "/relative")!) == nil)
    }
}

// MARK: - Expiry

extension SetCookieParserTests {
    @Test("SetCookieParserTests: Verifies Max-Age counts seconds from now")
    func testMaxAge() throws {
        let cookie = try #require(parse("id=1; Max-Age=3600"))

        #expect(cookie.expiresAt == now.addingTimeInterval(3600))
    }

    @Test(
        "SetCookieParserTests: Verifies a Max-Age of zero or less means already expired",
        arguments: ["0", "-1", "-0", "-99999999999999999999999"]
    )
    func testMaxAgeExpired(value: String) throws {
        let cookie = try #require(parse("id=1; Max-Age=\(value)"))

        #expect(cookie.expiresAt == .distantPast)
        #expect(cookie.isExpired(at: now))
    }

    @Test("SetCookieParserTests: Verifies a Max-Age too large for an Int never expires")
    func testMaxAgeOverflow() throws {
        let cookie = try #require(parse("id=1; Max-Age=99999999999999999999999"))

        #expect(cookie.expiresAt == .distantFuture)
    }

    @Test(
        "SetCookieParserTests: Verifies a malformed Max-Age is ignored",
        arguments: ["", "1a", "+5", "1.5", "-", "٣"]
    )
    func testMaxAgeMalformed(value: String) throws {
        let cookie = try #require(parse("id=1; Max-Age=\(value)"))

        #expect(cookie.expiresAt == nil)
    }

    @Test(
        "SetCookieParserTests: Verifies Max-Age wins over Expires in either order",
        arguments: [
            "id=1; Expires=Sun, 06 Nov 1994 08:49:37 GMT; Max-Age=60",
            "id=1; Max-Age=60; Expires=Sun, 06 Nov 1994 08:49:37 GMT",
        ]
    )
    func testMaxAgeWinsOverExpires(header: String) throws {
        let cookie = try #require(parse(header))

        #expect(cookie.expiresAt == now.addingTimeInterval(60))
    }

    @Test(
        "SetCookieParserTests: Verifies Expires reads the date formats servers send",
        arguments: [
            "Sun, 06 Nov 1994 08:49:37 GMT",
            "Sunday, 06-Nov-94 08:49:37 GMT",
            "Sun Nov  6 08:49:37 1994",
            "sun, 6 NOV 1994 8:49:37",
            "06 November 1994 08:49:37pm",
            "Sun, 06 Nov 1994 08:49:37 GMT (heure d’été)",
        ]
    )
    func testExpiresFormats(date: String) throws {
        let cookie = try #require(parse("id=1; Expires=\(date)"))
        let expected = utc(1994, 11, 6, 8).addingTimeInterval(49 * 60 + 37)

        #expect(cookie.expiresAt == expected)
    }

    @Test(
        "SetCookieParserTests: Verifies two-digit years map to 1970 through 2069",
        arguments: [("70", 1970), ("99", 1999), ("00", 2000), ("69", 2069)]
    )
    func testTwoDigitYears(year: String, expected: Int) throws {
        let cookie = try #require(parse("id=1; Expires=01 Jan \(year) 00:00:00 GMT"))

        #expect(cookie.expiresAt == utc(expected, 1, 1))
    }

    @Test(
        "SetCookieParserTests: Verifies an invalid Expires is ignored",
        arguments: [
            "not a date",
            "06 Nov 1994",
            "Nov 1994 08:49:37",
            "06 1994 08:49:37",
            "06 Nov 08:49:37",
            "32 Nov 1994 08:49:37",
            "00 Nov 1994 08:49:37",
            "30 Feb 1994 08:49:37",
            "06 Nov 1600 08:49:37",
            "06 Nov 1994 24:00:00",
            "06 Nov 1994 08:60:00",
            "06 Nov 1994 08:49:60",
            "06 Nov 1994 08:49",
            "06 Nov 1994 08-49-37",
            "06 Nov 1994 123:49:37",
            "06 Nov 1994 08:49:",
        ]
    )
    func testInvalidExpires(date: String) throws {
        let cookie = try #require(parse("id=1; Expires=\(date)"))

        #expect(cookie.expiresAt == nil)
    }
}

// MARK: - Domain and Path

extension SetCookieParserTests {
    @Test(
        "SetCookieParserTests: Verifies a Domain the host belongs to widens the cookie",
        arguments: ["example.com", ".example.com", "EXAMPLE.com", "api.example.com"]
    )
    func testDomain(domain: String) throws {
        let cookie = try #require(parse("id=1; Domain=\(domain)"))

        #expect(cookie.domain == Cookie.canonicalDomain(domain))
        #expect(!cookie.isHostOnly)
    }

    @Test(
        "SetCookieParserTests: Verifies a Domain the host doesn't belong to rejects the cookie",
        arguments: ["evil.com", "other.example.com", "pi.example.com", "v1.api.example.com"]
    )
    func testForeignDomain(domain: String) {
        #expect(parse("id=1; Domain=\(domain)") == nil)
    }

    @Test("SetCookieParserTests: Verifies an empty Domain is ignored")
    func testEmptyDomain() throws {
        let cookie = try #require(parse("id=1; Domain="))

        #expect(cookie.domain == "api.example.com")
        #expect(cookie.isHostOnly)
    }

    @Test("SetCookieParserTests: Verifies an IP address host can't widen to a parent")
    func testIPAddressDomain() {
        let url = URL(string: "http://10.0.0.1/")!

        #expect(parse("id=1; Domain=0.0.1", from: url) == nil)
        #expect(parse("id=1; Domain=10.0.0.1", from: url)?.domain == "10.0.0.1")
    }

    @Test(
        "SetCookieParserTests: Verifies a Path that doesn't start with '/' uses the default path",
        arguments: [("id=1; Path=/a/b", "/a/b"), ("id=1; Path=", "/v1"), ("id=1; Path=a", "/v1")]
    )
    func testPath(header: String, expected: String) throws {
        let cookie = try #require(parse(header))

        #expect(cookie.path == expected)
    }
}

// MARK: - Flags and Unknown Attributes

extension SetCookieParserTests {
    @Test("SetCookieParserTests: Verifies Secure and HttpOnly are read in any case")
    func testFlags() throws {
        let cookie = try #require(parse("id=1; SECURE; httponly"))

        #expect(cookie.isSecure)
        #expect(cookie.isHTTPOnly)
    }

    @Test("SetCookieParserTests: Verifies unknown and empty attributes are ignored")
    func testUnknownAttributesAreIgnored() throws {
        let cookie = try #require(
            parse("id=1; SameSite=Lax; Partitioned; ; Priority = High")
        )

        #expect(cookie.name == "id")
        #expect(cookie.value == "1")
        #expect(cookie.path == "/v1")
    }

    @Test("SetCookieParserTests: Verifies the last of a repeated attribute wins")
    func testLastAttributeWins() throws {
        let cookie = try #require(parse("id=1; Path=/a; Domain=api.example.com; Path=/b"))

        #expect(cookie.path == "/b")
    }
}
