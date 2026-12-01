import AsyncHTTPClient
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing

@testable import NetSkein
@testable import NetSkeinTesting

struct MockHTTPClientTests {
    @Test(
        "MockHTTPClientTests: Verify that the first matching stub returns success on the first execution"
    )
    func executeReturnsSuccessOnFirstMatch() async throws {
        let expectedBuffer = ByteBuffer(string: "Hello World")
        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { $0 == "https://example.com" },
            outcome: .response(status: .ok, headers: [:], body: expectedBuffer)
        )

        let client = MockHTTPClient(stubs: [stub])
        let request = HTTPClientRequest(url: "https://example.com")

        let response = try await client.execute(request, timeout: .seconds(1))

        #expect(response.status == .ok)
    }

    @Test(
        "MockHTTPClientTests: Verify that an unhandled route throws an invalidRequest naming the request"
    )
    func executeThrowsUnhandledRequestWhenNoMatchFound() async {
        let client = MockHTTPClient(stubs: [])
        let request = HTTPClientRequest(url: "https://example.com")

        await #expect {
            _ = try await client.execute(request, timeout: .seconds(1))
        } throws: { error in
            let error = error as? NetSkeinError
            let message = error?.errorDescription ?? ""
            return error?.kind == .invalidRequest
                && message.contains("GET")
                && message.contains("https://example.com")
        }
    }

    @Test(
        "MockHTTPClientTests: Verify sequential matching loops properly through available stubs across multiple calls"
    )
    func executeUsesSequentialStubOnMultipleCalls() async throws {
        let stub1 = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let stub2 = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            outcome: .response(status: .accepted, headers: [:], body: nil)
        )

        let client = MockHTTPClient(stubs: [stub1, stub2])
        let request = HTTPClientRequest(url: "https://example.com")

        let res1 = try await client.execute(request, timeout: .seconds(1))
        #expect(res1.status == .ok)

        let res2 = try await client.execute(request, timeout: .seconds(1))
        #expect(res2.status == .accepted)
    }

    @Test(
        "MockHTTPClientTests: Verify fallback mechanism targets the last matching stub when calls exceed stub capacity"
    )
    func executeFallsBackToLastMatchWhenCallCountExceedsStubs() async throws {
        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            outcome: .response(status: .created, headers: [:], body: nil)
        )

        let client = MockHTTPClient(stubs: [stub])
        let request = HTTPClientRequest(url: "https://example.com")

        let res1 = try await client.execute(request, timeout: .seconds(1))
        #expect(res1.status == .created)

        let res2 = try await client.execute(request, timeout: .seconds(1))
        #expect(res2.status == .created)
    }

    @Test(
        "MockHTTPClientTests: Verify requestValidator propagates designated verification errors upon execution failure"
    )
    func executeTriggersRequestValidatorAndPropagatesError() async {
        struct DummyValidationError: Error {}

        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            requestValidator: { _ in
                throw DummyValidationError()
            },
            outcome: .response(status: .ok, headers: [:], body: nil),
        )

        let client = MockHTTPClient(stubs: [stub])
        let request = HTTPClientRequest(url: "https://example.com")

        await #expect(throws: DummyValidationError.self) {
            _ = try await client.execute(request, timeout: .seconds(1))
        }
    }

    @Test(
        "MockHTTPClientTests: Verify that delay constraints are applied correctly to the async execution lifecycle"
    )
    func executeAppliesDelayWhenSpecified() async throws {
        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            delay: .milliseconds(100),
            requestValidator: nil,
            outcome: .response(status: .ok, headers: [:], body: nil)
        )

        let client = MockHTTPClient(stubs: [stub])
        let request = HTTPClientRequest(url: "https://example.com")

        let clock = ContinuousClock()
        let duration = try await clock.measure {
            _ = try await client.execute(request, timeout: .seconds(1))
        }

        #expect(duration >= .milliseconds(100))
    }

    @Test(
        "MockHTTPClientTests: Verify that custom defined mock environment errors throw accurately when executing failure outcome"
    )
    func executeThrowsErrorWhenOutcomeIsFailure() async {
        struct MockNetworkError: Error, Equatable {}

        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { _ in true },
            outcome: .error(MockNetworkError())
        )

        let client = MockHTTPClient(stubs: [stub])
        let request = HTTPClientRequest(url: "https://example.com")

        await #expect(throws: MockNetworkError.self) {
            _ = try await client.execute(request, timeout: .seconds(1))
        }
    }

    @Test(
        "MockHTTPClientTests: Verify that the designated closure evaluates seamlessly during the lifecycle shutdown process"
    )
    func shutdownExecutesOnShutdownClosure() async throws {
        let isShutdownCalled = NIOLockedValueBox(false)

        let client = MockHTTPClient(stubs: []) {
            isShutdownCalled.withLockedValue { $0 = true }
        }

        let checkBefore = isShutdownCalled.withLockedValue { $0 }
        #expect(checkBefore == false)

        try await client.shutdown()

        let checkAfter = isShutdownCalled.withLockedValue { $0 }
        #expect(checkAfter == true)
    }

    @Test(
        "MockHTTPClientTests: Verify that standard completion pathways execute seamlessly even if onShutdown defaults to nil"
    )
    func shutdownDoesNotThrowWhenOnShutdownIsNil() async throws {
        let client = MockHTTPClient(stubs: [])

        try await client.shutdown()
        #expect(true)  // Confirms control flow transitions perfectly without crashing
    }
}

// MARK: - Validation

extension MockHTTPClientTests {
    private func request(
        _ method: HTTPMethod = .GET,
        headers: [(String, String)] = []
    ) -> HTTPClientRequest {
        var request = HTTPClientRequest(url: "https://example.com")
        request.method = method
        for (name, value) in headers { request.headers.add(name: name, value: value) }
        return request
    }

    @Test(
        "MockHTTPClientTests: Verify a header name that is not a token is refused and not recorded",
        arguments: ["X Bad", "X:Bad", "X/Bad", "X(Bad)", "X\"Bad"]
    )
    func executeRefusesInvalidHeaderName(name: String) async {
        let client = MockHTTPClient(stubs: [.get("https://example.com")])

        await #expect(throws: HTTPClientError.invalidHeaderFieldNames([name])) {
            _ = try await client.execute(request(headers: [(name, "v")]), timeout: .seconds(1))
        }
        #expect(client.requests.isEmpty)
    }

    @Test(
        "MockHTTPClientTests: Verify a header value with a control character is refused",
        arguments: ["a\r\nInjected: 1", "a\nb", "a\rb", "a\u{0}b", "a\u{1}b", "a\u{7F}b"]
    )
    func executeRefusesInvalidHeaderValue(value: String) async {
        let client = MockHTTPClient(stubs: [.get("https://example.com")])

        await #expect(throws: HTTPClientError.invalidHeaderFieldValues([value])) {
            let invalid = request(headers: [("X-Test", value)])
            _ = try await client.execute(invalid, timeout: .seconds(1))
        }
        #expect(client.requests.isEmpty)
    }

    @Test("MockHTTPClientTests: Verify tokens, tabs and non-ASCII values are accepted")
    func executeAcceptsValidHeaders() async throws {
        let client = MockHTTPClient(stubs: [.get("https://example.com")])
        let headers = [
            ("X-Test", "a\tb"), ("X-Empty", ""), ("X-Accent", "café ✓"),
            ("!#$%&'*+-.^_`|~AZaz09", "v"),
        ]

        let response = try await client.execute(request(headers: headers), timeout: .seconds(1))

        #expect(response.status == .ok)
        #expect(client.requests.count == 1)
    }

    @Test("MockHTTPClientTests: Verify a TRACE request with a body is refused")
    func executeRefusesTraceWithBody() async {
        let client = MockHTTPClient(stubs: [.request(.TRACE, url: "https://example.com")])
        var traced = request(.TRACE)
        traced.body = .bytes(ByteBuffer(string: "x"))

        await #expect(throws: HTTPClientError.traceRequestWithBody) {
            _ = try await client.execute(traced, timeout: .seconds(1))
        }
        #expect(client.requests.isEmpty)
    }

    @Test("MockHTTPClientTests: Verify a TRACE request without a body is accepted")
    func executeAcceptsTraceWithoutBody() async throws {
        let client = MockHTTPClient(stubs: [.request(.TRACE, url: "https://example.com")])

        let response = try await client.execute(request(.TRACE), timeout: .seconds(1))

        #expect(response.status == .ok)
    }

    @Test(
        "MockHTTPClientTests: Verify a client reports a refused request as invalidRequest, once"
    )
    func clientReportsRefusedRequestAsInvalidRequest() async throws {
        let client = NetSkeinClient.testing()
            .retryPolicy(.standard(backoff: .immediate))
            .addStub(.get("https://example.com"))
            .build()

        do {
            _ = try await client.get("https://example.com").header("X-Test", "a\r\nb").send()
            Issue.record("Expected invalidRequest")
        } catch {
            #expect(error.kind == .invalidRequest)
        }

        #expect(client.mock?.requests.isEmpty == true)
    }
}
