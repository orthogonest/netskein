import Foundation
import Testing

@testable import NetSkein

struct MemoryCookieJarTests {
    private let url = URL(string: "https://api.example.com/v1/users")!

    private func cookie(
        _ name: String,
        _ value: String = "1",
        path: String = "/",
        expiresAt: Date? = nil,
        createdAt: Date = .now
    ) -> Cookie {
        Cookie(
            name: name,
            value: value,
            domain: "api.example.com",
            path: path,
            expiresAt: expiresAt,
            createdAt: createdAt
        )
    }
}

extension MemoryCookieJarTests {
    @Test("MemoryCookieJarTests: Verifies stored cookies are returned only for matching URLs")
    func testReturnsMatchingCookies() {
        let jar = MemoryCookieJar()
        jar.store([cookie("a"), cookie("b", path: "/v2")], from: url)

        #expect(jar.cookies(for: url).map(\.name) == ["a"])
        #expect(jar.cookies(for: URL(string: "https://other.com/")!).isEmpty)
    }

    @Test("MemoryCookieJarTests: Verifies a cookie with the same ID replaces the old one")
    func testReplacesAndKeepsCreationTime() throws {
        let jar = MemoryCookieJar()
        let created = Date(timeIntervalSince1970: 1_000)
        jar.set(cookie("id", "old", createdAt: created))

        jar.set(cookie("id", "new"))

        let stored = try #require(jar.cookies(for: url).first)
        #expect(jar.cookies(for: url).count == 1)
        #expect(stored.value == "new")
        #expect(stored.createdAt == created)
    }

    @Test("MemoryCookieJarTests: Verifies the same name on different paths is two cookies")
    func testSameNameDifferentPath() {
        let jar = MemoryCookieJar()
        jar.set(cookie("id", "root"))
        jar.set(cookie("id", "v1", path: "/v1"))

        #expect(Set(jar.cookies(for: url).map(\.value)) == ["root", "v1"])
    }

    @Test("MemoryCookieJarTests: Verifies an expired cookie deletes the stored one")
    func testExpiredCookieDeletes() {
        let jar = MemoryCookieJar()
        jar.set(cookie("id"))

        jar.store([cookie("id", "", expiresAt: .distantPast)], from: url)

        #expect(jar.cookies(for: url).isEmpty)
    }

    @Test("MemoryCookieJarTests: Verifies a cookie that expires while stored stops being sent")
    func testExpiresWhileStored() async throws {
        let jar = MemoryCookieJar()
        jar.set(cookie("id", expiresAt: .now.addingTimeInterval(0.05)))
        #expect(jar.cookies(for: url).count == 1)

        try await Task.sleep(for: .milliseconds(100))

        #expect(jar.cookies(for: url).isEmpty)
    }

    @Test("MemoryCookieJarTests: Verifies clear removes every cookie")
    func testClear() {
        let jar = MemoryCookieJar()
        jar.set(cookie("a"))
        jar.set(cookie("b"))

        jar.clear()

        #expect(jar.cookies(for: url).isEmpty)
    }

    @Test("MemoryCookieJarTests: Verifies the jar is safe under concurrent writes")
    func testConcurrentWrites() async {
        let jar = MemoryCookieJar()

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                group.addTask {
                    jar.set(cookie("cookie_\(index)"))
                }
            }
        }

        #expect(jar.cookies(for: url).count == 100)
    }
}
