import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import Testing

@testable import NetSkein

struct NetSkeinResponseTests {
    struct SampleUser: Codable, Equatable {
        let id: Int
        let name: String
    }

    struct MockError: Error, Codable, Equatable {
        let errorCode: String
        let reason: String
    }

    @Test("NetSkeinResponseTests: Verifies successful body collection and basic extraction methods")
    func testSuccessfulResponseCollection() async throws {
        let allocator = ByteBufferAllocator()
        var mockBody = allocator.buffer(capacity: 12)
        mockBody.writeString("Hello NetSkein")

        let clientResponse = HTTPClientResponse(
            status: .ok,
            headers: ["Content-Type": "text/plain"],
            body: .bytes(mockBody)
        )

        let response = try await NetSkeinResponse(
            underlyingResponse: clientResponse,
            maxBytes: 1024
        )

        #expect(response.status == .ok)
        #expect(response.headers.first(name: "Content-Type") == "text/plain")
        #expect(response.bytes()?.readableBytes == 14)
        #expect(response.text() == "Hello NetSkein")
    }

    @Test(
        "NetSkeinResponseTests: Ensures empty response bodies return nil when parsing to text"
    )
    func testTextEmptyBodyNil() async throws {
        let clientResponse = HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer()))
        let response = try await NetSkeinResponse(underlyingResponse: clientResponse, maxBytes: 10)

        #expect(response.text() == nil)
    }

    @Test(
        "NetSkeinResponseTests: Verifies validate returns self on 2xx and throws badStatus on non-2xx codes"
    )
    func testErrorForStatusBehavior() async throws {
        // Test Success Case (HTTP 200)
        let successClientResponse = HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer()))
        let successResponse = try await NetSkeinResponse(
            underlyingResponse: successClientResponse,
            maxBytes: 10
        )

        // Should not throw and return self
        let verifiedResponse = try successResponse.validate()
        #expect(verifiedResponse.status == .ok)

        // Test Failure Case (HTTP 404)
        let failureClientResponse = HTTPClientResponse(
            status: .notFound,
            body: .bytes(ByteBuffer())
        )
        let failureResponse = try await NetSkeinResponse(
            underlyingResponse: failureClientResponse,
            maxBytes: 10
        )

        // Should throw NetSkeinError with clientError kind
        #expect(throws: NetSkeinError.self) {
            try failureResponse.validate()
        }
    }

    @Test(
        "NetSkeinResponseTests: Verifies throws custom json error on non-2xx codes"
    )
    func testCustomJSONResponseError() async throws {
        // Test Success Case (HTTP 200)
        let successClientResponse = HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer()))
        let successResponse = try await NetSkeinResponse(
            underlyingResponse: successClientResponse,
            maxBytes: 10
        )

        // Should not throw and return self
        let verifiedResponse = try successResponse.validate(decoding: MockError.self)
        #expect(verifiedResponse.status == .ok)

        // Test Not Found Case (HTTP 404)
        let expectedError = MockError(
            errorCode: "RESOURCE_NOT_FOUND",
            reason: "User with ID 42 does not exist."
        )
        let errorData = try JSONEncoder().encode(expectedError)
        var errorBuffer = ByteBufferAllocator().buffer(capacity: errorData.count)
        errorBuffer.writeBytes(errorData)

        let failureClientResponse = HTTPClientResponse(
            status: .notFound,
            body: .bytes(errorBuffer)
        )
        let failureResponse = try await NetSkeinResponse(
            underlyingResponse: failureClientResponse,
            maxBytes: 1024
        )

        #expect(throws: expectedError) {
            try failureResponse.validate(decoding: MockError.self)
        }
    }

    @Test(
        "NetSkeinResponseTests: Verifies throws custom html error on non-2xx codes"
    )
    func testCustomHTMLResponseError() async throws {
        let htmlBuffer = ByteBuffer(string: "<html><body>502 Bad Gateway</body></html>")
        let gatewayClientResponse = HTTPClientResponse(
            status: .badGateway,
            body: .bytes(htmlBuffer)
        )
        let gatewayResponse = try await NetSkeinResponse(
            underlyingResponse: gatewayClientResponse,
            maxBytes: 1024
        )

        #expect(throws: NetSkeinError.self) {
            try gatewayResponse.validate(decoding: MockError.self)
        }
    }

    @Test("NetSkeinResponseTests: Verifies clean JSON decoding into concrete Decodable models")
    func testJSONDecodingSuccess() async throws {
        let allocator = ByteBufferAllocator()
        var jsonBuffer = allocator.buffer(capacity: 32)
        jsonBuffer.writeString("{\"id\": 42, \"name\": \"John Doe\"}")

        let clientResponse = HTTPClientResponse(status: .ok, body: .bytes(jsonBuffer))
        let response = try await NetSkeinResponse(underlyingResponse: clientResponse, maxBytes: 100)

        let user = try response.json(SampleUser.self)
        #expect(user == SampleUser(id: 42, name: "John Doe"))
    }

    @Test(
        "NetSkeinResponseTests: Ensures empty response bodies throw emptyResponseBody when parsing JSON"
    )
    func testJSONDecodingEmptyBodyThrows() async throws {
        let clientResponse = HTTPClientResponse(status: .ok, body: .bytes(ByteBuffer()))
        let response = try await NetSkeinResponse(underlyingResponse: clientResponse, maxBytes: 10)

        #expect(throws: NetSkeinError.self) {
            try response.json(SampleUser.self)
        }
    }

    @Test(
        "NetSkeinResponseTests: Ensures malformed JSON layouts throw custom invalidPayload error kind"
    )
    func testJSONDecodingMalformedThrows() async throws {
        let allocator = ByteBufferAllocator()
        var brokenJson = allocator.buffer(capacity: 10)
        brokenJson.writeString("{ invalid-json }")

        let clientResponse = HTTPClientResponse(status: .ok, body: .bytes(brokenJson))
        let response = try await NetSkeinResponse(underlyingResponse: clientResponse, maxBytes: 100)

        #expect(throws: NetSkeinError.self) {
            try response.json(SampleUser.self)
        }
    }

    @Test(
        "NetSkeinResponseTests: Ensures body collection throws networkFailure when exceeding maxBytes payload threshold"
    )
    func testMaxBytesThresholdBreachThrows() async throws {
        let allocator = ByteBufferAllocator()
        var oversizedBuffer = allocator.buffer(capacity: 20)
        oversizedBuffer.writeString("This is a very long text")  // 24 bytes

        let clientResponse = HTTPClientResponse(status: .ok, body: .bytes(oversizedBuffer))

        // Should throw NetSkeinError during initialization due to collect(upTo:) threshold breach
        await #expect(throws: NetSkeinError.self) {
            // Max received 5 bytes
            try await NetSkeinResponse(underlyingResponse: clientResponse, maxBytes: 5)
        }
    }
}

// MARK: - Charset

extension NetSkeinResponseTests {
    private func response(
        _ bytes: [UInt8],
        contentType: String? = nil
    ) async throws -> NetSkeinResponse {
        var headers = HTTPHeaders()
        if let contentType { headers.add(name: "Content-Type", value: contentType) }
        return try await NetSkeinResponse(
            underlyingResponse: HTTPClientResponse(
                status: .ok,
                headers: headers,
                body: .bytes(ByteBuffer(bytes: bytes))
            ),
            maxBytes: 1024
        )
    }

    @Test(
        "NetSkeinResponseTests: Verifies text() decodes with the charset of the Content-Type",
        arguments: [
            "text/plain; charset=iso-8859-1",
            "text/plain; charset=\"ISO-8859-1\"",
            "text/plain;format=flowed; CHARSET = Latin1",
        ]
    )
    func testTextUsesCharset(contentType: String) async throws {
        // 0xE9 is "é" in ISO-8859-1, and not valid UTF-8 on its own
        let response = try await response([0x63, 0x61, 0x66, 0xE9], contentType: contentType)

        #expect(response.text() == "café")
    }

    @Test("NetSkeinResponseTests: Verifies text() decodes UTF-16 with a charset")
    func testTextUTF16() async throws {
        let response = try await response(
            [0x63, 0x00, 0x61, 0x00, 0x66, 0x00, 0xE9, 0x00],
            contentType: "text/plain; charset=utf-16le"
        )

        #expect(response.text() == "café")
    }

    @Test(
        "NetSkeinResponseTests: Verifies text() uses UTF-8 without a usable charset",
        arguments: [
            nil, "text/plain", "text/plain; charset=utf-8", "text/plain; charset=klingon",
            "text/plain; charset", "text/plain; format=flowed",
        ] as [String?]
    )
    func testTextDefaultsToUTF8(contentType: String?) async throws {
        let response = try await response(Array("café".utf8), contentType: contentType)

        #expect(response.text() == "café")
    }

    @Test("NetSkeinResponseTests: Verifies text() falls back to UTF-8 on bytes the charset rejects")
    func testTextFallsBackWhenCharsetCannotDecode() async throws {
        // 0xE9 is not US-ASCII, and not valid UTF-8 either
        let response = try await response(
            [0x63, 0xE9],
            contentType: "text/plain; charset=us-ascii"
        )

        #expect(response.text() == "c\u{FFFD}")
    }
}
