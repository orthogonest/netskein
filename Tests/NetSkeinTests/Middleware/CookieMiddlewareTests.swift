import AsyncHTTPClient
import Foundation
import Logging
import NIOConcurrencyHelpers
import NIOHTTP1
import Testing

@testable import NetSkein
@testable import NetSkeinTesting

struct CookieMiddlewareTests {
    private let profileURL = "https://api.example.com/profile"

    private func sessionCookie() -> Cookie {
        Cookie(name: "session_id", value: "token_123", domain: "api.example.com")
    }

    /// A client whose stub for `url` records the `Cookie` header it receives.
    private func client(
        jar: some CookieJar,
        url: String,
        setCookies: [String] = [],
        sentCookie: NIOLockedValueBox<String?>
    ) -> NetSkeinClient {
        var headers = HTTPHeaders()
        for setCookie in setCookies {
            headers.add(name: "Set-Cookie", value: setCookie)
        }
        let stub = HTTPStub(
            method: .GET,
            url: url,
            requestValidator: { request in
                sentCookie.withLockedValue { $0 = request.headers.first(name: "Cookie") }
            },
            outcome: .response(status: .ok, headers: headers, body: nil)
        )
        return NetSkeinClient.testing().cookieJar(jar).addStub(stub).build()
    }
}

// MARK: - Sending and Storing

extension CookieMiddlewareTests {
    @Test("CookieMiddlewareTests: Verifies the jar's cookies are sent and new ones stored")
    func testSendsAndStoresCookies() async throws {
        let jar = MemoryCookieJar()
        jar.set(sessionCookie())
        let sentCookie = NIOLockedValueBox<String?>(nil)
        let client = client(
            jar: jar,
            url: profileURL,
            setCookies: ["user=octocat; Path=/; Secure", "malformed_cookie_no_equal_sign"],
            sentCookie: sentCookie
        )

        _ = try await client.get(profileURL).send()

        #expect(sentCookie.withLockedValue { $0 } == "session_id=token_123")
        let stored = jar.cookies(for: URL(string: profileURL)!)
        #expect(Set(stored.map(\.name)) == ["session_id", "user"])
    }

    @Test("CookieMiddlewareTests: Verifies a server deletes a cookie with Max-Age=0")
    func testServerDeletesCookie() async throws {
        let jar = MemoryCookieJar()
        jar.set(sessionCookie())
        let sentCookie = NIOLockedValueBox<String?>(nil)
        let client = client(
            jar: jar,
            url: profileURL,
            setCookies: ["session_id=; Path=/; Max-Age=0"],
            sentCookie: sentCookie
        )

        _ = try await client.get(profileURL).send()
        _ = try await client.get(profileURL).send()

        #expect(sentCookie.withLockedValue { $0 } == nil)
        #expect(jar.cookies(for: URL(string: profileURL)!).isEmpty)
    }

    @Test("CookieMiddlewareTests: Verifies a secure cookie isn't sent over http")
    func testSecureCookieNotSentOverHTTP() async throws {
        let jar = MemoryCookieJar()
        var cookie = sessionCookie()
        cookie.isSecure = true
        jar.set(cookie)
        let sentCookie = NIOLockedValueBox<String?>("unset")
        let client = client(
            jar: jar,
            url: "http://api.example.com/profile",
            sentCookie: sentCookie
        )

        _ = try await client.get("http://api.example.com/profile").send()

        #expect(sentCookie.withLockedValue { $0 } == nil)
    }

    @Test("CookieMiddlewareTests: Verifies a domain cookie is sent to a subdomain")
    func testDomainCookieSentToSubdomain() async throws {
        let jar = MemoryCookieJar()
        let sentCookie = NIOLockedValueBox<String?>(nil)
        let login = client(
            jar: jar,
            url: "https://example.com/login",
            setCookies: ["sso=1; Domain=example.com"],
            sentCookie: sentCookie
        )
        let api = client(jar: jar, url: profileURL, sentCookie: sentCookie)

        _ = try await login.get("https://example.com/login").send()
        _ = try await api.get(profileURL).send()

        #expect(sentCookie.withLockedValue { $0 } == "sso=1")
    }

    @Test("CookieMiddlewareTests: Verifies cookies are sent longest path first, then oldest")
    func testHeaderOrder() {
        let old = Date(timeIntervalSince1970: 1)
        let new = Date(timeIntervalSince1970: 2)
        let cookies = [
            Cookie(name: "newRoot", value: "1", domain: "a.com", createdAt: new),
            Cookie(name: "deep", value: "2", domain: "a.com", path: "/a/b", createdAt: new),
            Cookie(name: "oldRoot", value: "3", domain: "a.com", createdAt: old),
            Cookie(name: "mid", value: "4", domain: "a.com", path: "/a", createdAt: old),
        ]

        #expect(cookies.header == "deep=2; mid=4; oldRoot=3; newRoot=1")
        #expect([Cookie]().header == nil)
    }

    @Test("CookieMiddlewareTests: Verifies client middleware sees the Cookie header")
    func testRunsBeforeClientMiddleware() async throws {
        let jar = MemoryCookieJar()
        jar.set(sessionCookie())

        let seenCookie = NIOLockedValueBox<String?>(nil)
        let stub = HTTPStub(
            method: .GET,
            url: profileURL,
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing()
            .cookieJar(jar)
            .using { request, _, next in
                seenCookie.withLockedValue { $0 = request.headers.first(name: "Cookie") }
                return try await next(request)
            }
            .addStub(stub)
            .build()

        _ = try await client.get(profileURL).send()

        #expect(seenCookie.withLockedValue { $0 } == "session_id=token_123")
    }

    @Test("CookieMiddlewareTests: Verifies no cookie middleware is added without a jar")
    func testNotAddedWithoutJar() {
        let client = NetSkeinClient.testing().build()

        #expect(!client.attemptMiddlewares.contains { $0 is CookieMiddleware })
    }
}

// MARK: - Custom Jars

extension CookieMiddlewareTests {
    /// A jar written as an actor, the way a persisting jar might be.
    private actor RecordingJar: CookieJar {
        var stored: [Cookie] = []
        var storedFrom: URL?

        func cookies(for url: URL) -> [Cookie] {
            stored.filter { $0.matches(url) }
        }

        func store(_ cookies: [Cookie], from url: URL) {
            stored += cookies
            storedFrom = url
        }
    }

    @Test("CookieMiddlewareTests: Verifies a custom jar receives parsed cookies and is asked")
    func testCustomJar() async throws {
        let jar = RecordingJar()
        let sentCookie = NIOLockedValueBox<String?>(nil)
        let client = client(
            jar: jar,
            url: profileURL,
            setCookies: ["theme=dark; SameSite=Lax"],
            sentCookie: sentCookie
        )

        _ = try await client.get(profileURL).send()
        _ = try await client.get(profileURL).send()

        let stored = await jar.stored
        #expect(stored.count == 2)
        #expect(stored.first?.name == "theme")
        #expect(await jar.storedFrom == URL(string: profileURL))
        #expect(sentCookie.withLockedValue { $0 } == "theme=dark")
    }
}

// MARK: - Requests Without a Host

extension CookieMiddlewareTests {
    @Test("CookieMiddlewareTests: Verifies a URL without a host passes through untouched")
    func testURLWithoutHostPassesThrough() async throws {
        let jar = MemoryCookieJar()
        jar.set(sessionCookie())
        let sentHeaders = NIOLockedValueBox<HTTPHeaders>([:])

        let response = try await CookieMiddleware(jar: jar)
            .intercept(
                RequestHead(method: .GET, url: "/relative/path", headers: [:]),
                context: .testing()
            ) { request in
                sentHeaders.withLockedValue { $0 = request.headers }
                return HTTPClientResponse(status: .ok, headers: ["Set-Cookie": "user=octocat"])
            }

        #expect(response.status == .ok)
        #expect(sentHeaders.withLockedValue { $0 }.contains(name: "Cookie") == false)
        #expect(jar.cookies(for: URL(string: profileURL)!).map(\.name) == ["session_id"])
    }
}
