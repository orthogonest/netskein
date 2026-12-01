import Foundation
import NIOConcurrencyHelpers
import NIOHTTP1
import Testing

@testable import NetSkein

/// Requests that can't be sent as built, refused by AsyncHTTPClient before anything is sent.
struct InvalidRequestTests {
    @Test(
        "InvalidRequestTests: a URL the transport refuses fails once with invalidRequest",
        arguments: [
            "//api.example.com/users",  // No scheme
            "ftp://api.example.com/users",  // Unsupported scheme
            "http:///users",  // No host
        ]
    )
    func testRefusedURL(url: String) async throws {
        let attempts = NIOLockedValueBox(0)
        let breaker = CircuitBreaker(failureThreshold: 1)
        let client = NetSkeinClientBuilder()
            .retryPolicy(.standard(backoff: .immediate))
            .circuitBreaker(breaker)
            .using { request, _, next in
                attempts.withLockedValue { $0 += 1 }
                return try await next(request)
            }
            .build()

        do {
            _ = try await client.get(url).send()
            Issue.record("Expected send() to throw invalidRequest")
        } catch {
            #expect(error.kind == .invalidRequest)
            #expect(error.failureReason != nil)
        }

        #expect(attempts.withLockedValue { $0 } == 1)
        let key = CircuitBreaker.origin(of: RequestHead(method: .GET, url: url, headers: [:]))
        #expect(breaker.state(for: key) == .closed)
        try await client.shutdown()
    }

    /// Sends `request` through a client that retries, and checks it fails once with
    /// invalidRequest, since retrying a request that can't be sent as built can't help.
    private func expectRefused(
        _ request: (NetSkeinClient) throws -> NetSkeinRequest<BodyAttached>
    ) async throws {
        let attempts = NIOLockedValueBox(0)
        let client = NetSkeinClientBuilder()
            .retryPolicy(.standard(backoff: .immediate, retryNonIdempotent: true))
            .using { request, _, next in
                attempts.withLockedValue { $0 += 1 }
                return try await next(request)
            }
            .build()

        do {
            _ = try await request(client).send()
            Issue.record("Expected send() to throw invalidRequest")
        } catch let error as NetSkeinError {
            #expect(error.kind == .invalidRequest)
            #expect(error.failureReason != nil)
        } catch {
            Issue.record("Expected a NetSkeinError, got \(error)")
        }

        #expect(attempts.withLockedValue { $0 } == 1)
        try await client.shutdown()
    }

    @Test(
        "InvalidRequestTests: a header value HTTP forbids fails once with invalidRequest",
        arguments: ["a\r\nInjected: 1", "a\nInjected: 1", "a\u{0}b"]
    )
    func testRefusedHeaderValue(value: String) async throws {
        try await expectRefused { client in
            try client.post("https://api.example.com/users")
                .json(["k": "v"])
                .header("X-Test", value)
        }
    }

    @Test(
        "InvalidRequestTests: a header name HTTP forbids fails once with invalidRequest",
        arguments: ["X Bad", "X:Bad", "X-Ünï"]
    )
    func testRefusedHeaderName(name: String) async throws {
        try await expectRefused { client in
            try client.post("https://api.example.com/users")
                .json(["k": "v"])
                .header(name, "v")
        }
    }

    @Test("InvalidRequestTests: a TRACE with a body fails once with invalidRequest")
    func testRefusedTraceBody() async throws {
        try await expectRefused { client in
            try client.request(.TRACE, url: "https://api.example.com/users").json(["k": "v"])
        }
    }
}
