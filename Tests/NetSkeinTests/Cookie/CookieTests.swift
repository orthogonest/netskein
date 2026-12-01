import Foundation
import Testing

@testable import NetSkein

struct CookieTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }
}

// MARK: - Creating

extension CookieTests {
    @Test("CookieTests: Verifies the domain is lowercased and loses its leading dot")
    func testDomainIsCanonical() {
        let cookie = Cookie(name: "id", value: "1", domain: ".Example.COM")

        #expect(cookie.domain == "example.com")
        #expect(cookie.isHostOnly)
        #expect(cookie.path == "/")
    }

    @Test("CookieTests: Verifies the ID is the name, domain and path")
    func testID() {
        let cookie = Cookie(name: "id", value: "1", domain: "example.com", path: "/api")
        let other = Cookie(name: "id", value: "2", domain: "example.com", path: "/api")
        let otherPath = Cookie(name: "id", value: "1", domain: "example.com", path: "/")

        #expect(cookie.id == other.id)
        #expect(cookie.id != otherPath.id)
        #expect(cookie.id == Cookie.ID(name: "id", domain: "example.com", path: "/api"))
    }

    @Test("CookieTests: Verifies a cookie expires at its expiry date, not before")
    func testIsExpired() {
        let session = Cookie(name: "id", value: "1", domain: "example.com")
        let expiring = Cookie(name: "id", value: "1", domain: "example.com", expiresAt: now)

        #expect(!session.isExpired(at: now))
        #expect(!expiring.isExpired(at: now.addingTimeInterval(-1)))
        #expect(expiring.isExpired(at: now))
    }
}

// MARK: - Matching

extension CookieTests {
    @Test(
        "CookieTests: Verifies a host-only cookie matches its exact host only",
        arguments: [
            ("https://example.com/", true),
            ("https://EXAMPLE.com/", true),
            ("https://api.example.com/", false),
            ("https://example.org/", false),
        ]
    )
    func testHostOnlyDomain(url: String, expected: Bool) {
        let cookie = Cookie(name: "id", value: "1", domain: "example.com")

        #expect(cookie.matches(self.url(url), at: now) == expected)
    }

    @Test(
        "CookieTests: Verifies a domain cookie matches its domain and subdomains",
        arguments: [
            ("https://example.com/", true),
            ("https://api.example.com/", true),
            ("https://a.b.example.com/", true),
            ("https://badexample.com/", false),
            ("https://example.com.evil.org/", false),
        ]
    )
    func testDomainCookie(url: String, expected: Bool) {
        let cookie = Cookie(name: "id", value: "1", domain: "example.com", isHostOnly: false)

        #expect(cookie.matches(self.url(url), at: now) == expected)
    }

    @Test("CookieTests: Verifies an IP address never matches as a subdomain")
    func testIPAddressIsNotASubdomain() {
        let cookie = Cookie(name: "id", value: "1", domain: "0.1", isHostOnly: false)
        let ipv6 = Cookie(name: "id", value: "1", domain: "::1", isHostOnly: false)

        #expect(!cookie.matches(url("http://10.0.0.1/"), at: now))
        #expect(ipv6.matches(url("http://[::1]/"), at: now))
    }

    @Test(
        "CookieTests: Verifies the path matches itself and the paths under it",
        arguments: [
            ("/api", "https://example.com/api", true),
            ("/api", "https://example.com/api/users", true),
            ("/api", "https://example.com/api?q=1", true),
            ("/api", "https://example.com/apikey", false),
            ("/api", "https://example.com/", false),
            ("/api/", "https://example.com/api/users", true),
            ("/api/", "https://example.com/api", false),
            ("/", "https://example.com", true),
        ]
    )
    func testPath(cookiePath: String, url: String, expected: Bool) {
        let cookie = Cookie(name: "id", value: "1", domain: "example.com", path: cookiePath)

        #expect(cookie.matches(self.url(url), at: now) == expected)
    }

    @Test(
        "CookieTests: Verifies a secure cookie is sent only over https and wss",
        arguments: [
            ("https://example.com/", true),
            ("wss://example.com/", true),
            ("HTTPS://example.com/", true),
            ("http://example.com/", false),
            ("ws://example.com/", false),
            ("//example.com/", false),
        ]
    )
    func testSecure(url: String, expected: Bool) {
        let cookie = Cookie(name: "id", value: "1", domain: "example.com", isSecure: true)

        #expect(cookie.matches(self.url(url), at: now) == expected)
    }

    @Test("CookieTests: Verifies an expired cookie and a URL without a host never match")
    func testExpiredAndHostless() {
        let expired = Cookie(name: "id", value: "1", domain: "example.com", expiresAt: now)
        let cookie = Cookie(name: "id", value: "1", domain: "example.com")

        #expect(!expired.matches(url("https://example.com/"), at: now))
        #expect(!cookie.matches(url("/relative"), at: now))
    }

    @Test(
        "CookieTests: Verifies the default path is the directory of the request path",
        arguments: [
            ("https://example.com", "/"),
            ("https://example.com/", "/"),
            ("https://example.com/login", "/"),
            ("https://example.com/api/users", "/api"),
            ("https://example.com/api/users/", "/api/users"),
            ("https://example.com/api/users?next=/a/b", "/api"),
        ]
    )
    func testDefaultPath(url: String, expected: String) {
        #expect(Cookie.defaultPath(of: self.url(url)) == expected)
    }
}
