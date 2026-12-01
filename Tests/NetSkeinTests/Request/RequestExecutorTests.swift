import AsyncHTTPClient
import Foundation
import InMemoryTracing
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import Testing
import Tracing

@testable import NetSkein
@testable import NetSkeinTesting

struct RequestExecutorTests {
    struct MockStubOutageError: Error, CustomStringConvertible, Sendable {
        var description: String { "Simulated socket dropout." }
    }
}

// MARK: - Buffered Execution

extension RequestExecutorTests {
    @Test("RequestExecutorTests: Verifies buffered execution returns success response on 200 OK")
    func testBufferedExecutionSuccess() async throws {
        let expectedBuffer = ByteBuffer(string: "{\"status\":\"ok\"}")
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/data",
            outcome: .response(
                status: .ok,
                headers: ["Content-Type": "application/json"],
                body: expectedBuffer
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/data")

        let response = try await executor.send()

        #expect(response.status == .ok)
        #expect(response.headers.first(name: "Content-Type") == "application/json")
        #expect(response.text() == "{\"status\":\"ok\"}")
    }

    @Test(
        "RequestExecutorTests: Verifies retry loop recovers when transient 503 succeeds on next attempt"
    )
    func testBufferedExecutionRecoversViaRetry() async throws {
        let stubFail = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-recover") },
            outcome: .response(status: .serviceUnavailable, headers: [:], body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-recover") },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "Recovered!"))
        )

        let client = NetSkeinClient.testing()
            .addStubs([stubFail, stubSuccess])
            .build()

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/retry-recover",
            retryPolicy: .standard(maxRetries: 2, backoff: .immediate)
        )

        let response = try await executor.send()
        #expect(response.status == .ok)
        #expect(response.text() == "Recovered!")
    }

    @Test("RequestExecutorTests: Verifies retry loop exhausts retries and throws network failure")
    func testBufferedExecutionExhaustsRetries() async {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/fail",
            outcome: .error(MockStubOutageError())
        )
        let client = NetSkeinClient.testing().addStub(stub).build()

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/fail",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        await #expect(throws: NetSkeinError.self) {
            _ = try await executor.send()
        }
    }

    @Test(
        "RequestExecutorTests: Verifies checkCancellation throws cancelled when task is cancelled"
    )
    func testBufferedExecutionTaskCancellation() async throws {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/slow",
            delay: .milliseconds(500),
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/slow")

        let task = Task {
            try await executor.send()
        }
        task.cancel()

        let result = await task.result
        switch result {
        case .success:
            Issue.record("Expected task to fail with cancellation error")
        case .failure(let error):
            let netError = try #require(error as? NetSkeinError)
            #expect(netError.kind == .cancelled)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies retry backoff overrides delay when Retry-After is larger than backoff"
    )
    func testRetryAfterOverridesSmallerBackoff() async throws {
        var headers = HTTPHeaders()
        headers.add(name: "Retry-After", value: "1")  // 1 second > 0 nanoseconds

        let stubFail = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-after-override") },
            outcome: .response(status: .tooManyRequests, headers: headers, body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-after-override") },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "OK"))
        )

        let client = NetSkeinClient.testing().addStubs([stubFail, stubSuccess]).build()
        let policy = RetryPolicy(
            maxRetries: 1,
            backoff: .immediate,
            respectRetryAfterHeader: true
        ) { _ in true }

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/retry-after-override",
            retryPolicy: policy
        )
        let response = try await executor.send()
        #expect(response.status == .ok)
    }

    @Test("RequestExecutorTests: Verifies sleepBetweenRetries throws when cancelled during sleep")
    func testSleepBetweenRetriesCancellation() async throws {
        let stubFail = HTTPStub(
            method: .GET,
            url: "https://api.example.com/sleep-cancel",
            outcome: .response(status: .serviceUnavailable, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stubFail).build()

        let policy = RetryPolicy(
            maxRetries: 2,
            backoff: .constant(.seconds(2)),  // Long sleep so we can cancel during sleep
            respectRetryAfterHeader: false
        ) { _ in true }

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/sleep-cancel",
            retryPolicy: policy
        )

        let task = Task {
            try await executor.send()
        }

        // Give it time to fail attempt 0 and enter sleep
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        let result = await task.result
        switch result {
        case .success:
            Issue.record("Expected task to fail with cancellation during sleep")
        case .failure(let error):
            let netError = try #require(error as? NetSkeinError)
            #expect(netError.kind == .cancelled)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies buffered execution throws captured error when maxRetries is exhausted"
    )
    func testBufferedExecutionExhaustsAndThrows() async {
        let stub = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/exhaust-test") },
            outcome: .error(MockStubOutageError())
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/exhaust-test",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        do {
            _ = try await executor.send()
            Issue.record("Expected execute() to throw after retries exhausted")
        } catch {
            #expect(error.kind == .networkFailure)
        }
    }
}

// MARK: - Streaming Execution

extension RequestExecutorTests {
    @Test(
        "RequestExecutorTests: Verifies streaming execution streams chunks and returns response head"
    )
    func testStreamingExecutionSuccess() async throws {
        let payload = ByteBuffer(string: "chunk1_chunk2")
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/stream",
            outcome: .response(status: .ok, headers: ["Content-Length": "13"], body: payload)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/stream")

        let receivedBuffer = NIOLockedValueBox(ByteBuffer())
        let result = try await executor.stream { chunk, _, _ in
            _ = receivedBuffer.withLockedValue { $0.writeImmutableBuffer(chunk) }
        }

        #expect(result.status == .ok)
        #expect(result.headers.first(name: "Content-Length") == "13")
        #expect(receivedBuffer.withLockedValue { String(buffer: $0) } == "chunk1_chunk2")
    }

    @Test("RequestExecutorTests: Verifies streaming execution throws badStatus on non-2xx status")
    func testStreamingExecutionNon2xxThrows() async {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/stream-error",
            outcome: .response(status: .notFound, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-error",
            retryPolicy: .disabled
        )

        await #expect(throws: NetSkeinError.self) {
            _ = try await executor.stream { _, _, _ in }
        }
    }

    @Test(
        "RequestExecutorTests: Verifies streaming execution wraps consumer callback errors as callbackFailure"
    )
    func testStreamingExecutionCallbackError() async {
        struct MockConsumerError: Error {}

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/stream-callback-error",
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "data"))
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-callback-error",
            retryPolicy: .disabled
        )

        do {
            _ = try await executor.stream { _, _, _ in
                throw MockConsumerError()
            }
            Issue.record("Expected consumer callback error to throw callbackFailure")
        } catch {
            #expect(error.kind == .callbackFailure)
            #expect(error.failureReason != nil)
        }
    }

    @Test("RequestExecutorTests: Verifies streaming execution retries on failure and succeeds")
    func testStreamingExecutionRecoversViaRetry() async throws {
        let stubFail = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/stream-retry") },
            outcome: .response(status: .serviceUnavailable, headers: [:], body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/stream-retry") },
            outcome: .response(
                status: .ok,
                headers: ["Content-Length": "4"],
                body: ByteBuffer(string: "DATA")
            )
        )

        let client = NetSkeinClient.testing().addStubs([stubFail, stubSuccess]).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-retry",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        let result = try await executor.stream { _, _, _ in }
        #expect(result.status == .ok)
    }

    @Test(
        "RequestExecutorTests: Verifies streaming is not retried once a chunk reached the caller"
    )
    func testStreamingFailureAfterDeliveryIsNotRetried() async throws {
        let transport = StreamingHTTPClient(
            status: .ok,
            headers: [:],
            chunks: [ByteBuffer(string: "chunk-1;"), ByteBuffer(string: "chunk-2;")],
            failure: MockStubOutageError()
        )
        let client = NetSkeinClient(transport: transport, logger: Logger(label: LoggerLabel.test))
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-drop",
            retryPolicy: .standard(maxRetries: 2, backoff: .immediate)
        )
        let received = NIOLockedValueBox("")

        do {
            _ = try await executor.stream { chunk, _, _ in
                received.withLockedValue { $0 += String(buffer: chunk) }
            }
            Issue.record("Expected the stream to fail when the body drops mid-way")
        } catch {
            #expect(error.kind == .networkFailure)
        }

        #expect(transport.requestCount.withLockedValue { $0 } == 1)
        #expect(received.withLockedValue { $0 } == "chunk-1;chunk-2;")
    }

    @Test(
        "RequestExecutorTests: Verifies streaming is retried when the body fails before any chunk"
    )
    func testStreamingFailureBeforeDeliveryIsRetried() async throws {
        let transport = StreamingHTTPClient(
            status: .ok,
            headers: [:],
            chunks: [],
            failure: MockStubOutageError()
        )
        let client = NetSkeinClient(transport: transport, logger: Logger(label: LoggerLabel.test))
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-drop",
            retryPolicy: .standard(maxRetries: 2, backoff: .immediate)
        )

        do {
            _ = try await executor.stream { _, _, _ in }
            Issue.record("Expected the stream to fail on every attempt")
        } catch {
            #expect(error.kind == .networkFailure)
        }

        #expect(transport.requestCount.withLockedValue { $0 } == 3)
    }
}

// MARK: - File Download Execution

extension RequestExecutorTests {
    @Test(
        "RequestExecutorTests: Verifies fresh file download writes content to disk and tracks progress"
    )
    func testDownloadExecutionFresh() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_download_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let downloadData = ByteBuffer(string: "Downloaded content for testing.")
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/download-fresh",
            outcome: .response(status: .ok, headers: ["Content-Length": "31"], body: downloadData)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/download-fresh")

        let progressReported = NIOLockedValueBox(false)

        try await executor.download(
            to: destURL.path,
            resumption: .disabled,
            onProgress: { transferred, total in
                #expect(transferred == 31)
                #expect(total == 31)
                progressReported.withLockedValue { $0 = true }
            }
        )

        let writtenData = try Data(contentsOf: destURL)
        #expect(String(data: writtenData, encoding: .utf8) == "Downloaded content for testing.")
        #expect(progressReported.withLockedValue { $0 } == true)
    }

    @Test(
        "RequestExecutorTests: Verifies download resumption sends Range and appends on 206 Partial Content"
    )
    func testDownloadExecutionResumptionPartialContent() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_resume_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        // Create a pre-existing 10-byte file on disk
        let initialData = Data("0123456789".utf8)
        try initialData.write(to: destURL)

        let isRangeValidated = NIOLockedValueBox(false)

        // Mock 206 Partial Content response
        let appendChunk = ByteBuffer(string: "ABCDE")
        var responseHeaders = HTTPHeaders()
        responseHeaders.add(name: "Content-Range", value: "bytes 10-14/15")
        responseHeaders.add(name: "ETag", value: "\"valid-etag\"")

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            requestValidator: { request in
                #expect(request.headers.first(name: "Range") == "bytes=10-")
                #expect(request.headers.first(name: "If-Range") == "\"initial-etag\"")
                isRangeValidated.withLockedValue { $0 = true }
            },
            outcome: .response(status: .partialContent, headers: responseHeaders, body: appendChunk)
        )

        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file.bin")

        try await executor.download(
            to: destURL.path,
            resumption: .ifPossible(validator: "\"initial-etag\"")
        )

        #expect(isRangeValidated.withLockedValue { $0 } == true)

        let fullFileString = try String(contentsOf: destURL, encoding: .utf8)
        #expect(fullFileString == "0123456789ABCDE")
    }

    @Test(
        "RequestExecutorTests: Verifies a 206 that does not start where the file ends fails without appending",
        arguments: [
            "bytes 0-4/15",  // restarts at the beginning
            "bytes 11-15/16",  // skips a byte
            "items 10-14/15",  // not bytes
            "garbage",  // cannot be read at all
        ]
    )
    func testDownloadRejectsMismatchedContentRange(contentRange: String) async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_resume_mismatch_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }
        try Data("0123456789".utf8).write(to: destURL)

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .partialContent,
                headers: ["Content-Range": contentRange],
                body: ByteBuffer(string: "ABCDE")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/file.bin",
            retryPolicy: .disabled
        )

        do {
            try await executor.download(to: destURL.path, resumption: .ifPossible(validator: nil))
            Issue.record("Expected an invalidPayload error")
        } catch {
            #expect(error.kind == .invalidPayload)
        }

        // Nothing was appended, and the file starts over so the next attempt downloads it whole
        #expect(try Data(contentsOf: destURL).isEmpty)
    }

    @Test("RequestExecutorTests: Verifies a 206 for a fresh download must start at byte 0")
    func testDownloadFreshPartialContentMustStartAtZero() async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_fresh_range_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }
        // A 206 is appended to a file that exists. This one is empty, so nothing has been saved yet
        try Data().write(to: destURL)

        func attempt(_ contentRange: String) async throws(NetSkeinError) {
            let stub = HTTPStub(
                method: .GET,
                url: "https://api.example.com/file.bin",
                outcome: .response(
                    status: .partialContent,
                    headers: ["Content-Range": contentRange],
                    body: ByteBuffer(string: "ABCDE")
                )
            )
            let client = NetSkeinClient.testing().addStub(stub).build()
            let executor = makeExecutor(
                client: client,
                url: "https://api.example.com/file.bin",
                retryPolicy: .disabled
            )
            try await executor.download(to: destURL.path, resumption: .ifPossible(validator: nil))
        }

        try await attempt("bytes 0-4/5")
        #expect(try String(contentsOf: destURL, encoding: .utf8) == "ABCDE")

        // The file now has 5 bytes, so a resumed download continues at 5, not at 0
        do {
            try await attempt("bytes 0-4/5")
            Issue.record("Expected an invalidPayload error")
        } catch {
            #expect(error.kind == .invalidPayload)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies a download asks for no compression, unless the caller chose",
        arguments: [
            (false, nil, "identity"),  // a fresh download
            (true, nil, "identity"),  // a resumed download
            (false, "gzip", "gzip"),  // the caller's own choice wins
            (true, "br", "br"),
        ] as [(Bool, String?, String)]
    )
    func testDownloadAcceptEncoding(resumes: Bool, own: String?, expected: String) async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_accept_encoding_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }
        if resumes { try Data("0123456789".utf8).write(to: destURL) }

        let sent = NIOLockedValueBox<HTTPHeaders>([:])
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            requestValidator: { request in sent.withLockedValue { $0 = request.headers } },
            outcome: .response(
                status: resumes ? .partialContent : .ok,
                headers: resumes ? ["Content-Range": "bytes 10-14/15"] : [:],
                body: ByteBuffer(string: "ABCDE")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        var headers: HTTPHeaders = [:]
        if let own { headers.add(name: "Accept-Encoding", value: own) }
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/file.bin",
            headers: headers
        )

        try await executor.download(
            to: destURL.path,
            resumption: resumes ? .ifPossible(validator: nil) : .disabled
        )

        #expect(sent.withLockedValue { $0 }["Accept-Encoding"] == [expected])
    }

    @Test("RequestExecutorTests: Verifies send() does not set Accept-Encoding itself")
    func testSendLeavesAcceptEncodingAlone() async throws {
        let sent = NIOLockedValueBox<HTTPHeaders>([:])
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/page",
            requestValidator: { request in sent.withLockedValue { $0 = request.headers } },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "ok"))
        )
        let client = NetSkeinClient.testing().addStub(stub).build()

        _ = try await client.get("https://api.example.com/page").send()

        #expect(!sent.withLockedValue { $0 }.contains(name: "Accept-Encoding"))
    }

    @Test("RequestExecutorTests: Verifies a weak ETag is never sent as If-Range")
    func testDownloadResumptionIgnoresWeakValidator() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_resume_weak_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }
        try Data("0123456789".utf8).write(to: destURL)

        let sentHeaders = NIOLockedValueBox<HTTPHeaders>([:])
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            requestValidator: { request in sentHeaders.withLockedValue { $0 = request.headers } },
            outcome: .response(
                status: .partialContent,
                headers: ["Content-Range": "bytes 10-14/15"],
                body: ByteBuffer(string: "ABCDE")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file.bin")

        try await executor.download(
            to: destURL.path,
            resumption: .ifPossible(validator: "W/\"weak\"")
        )

        #expect(sentHeaders.withLockedValue { $0 }.first(name: "Range") == "bytes=10-")
        #expect(sentHeaders.withLockedValue { $0 }.contains(name: "If-Range") == false)
    }

    @Test(
        "RequestExecutorTests: Verifies resuming without a validator logs a warning",
        arguments: [(nil, true), ("\"etag\"", false), ("W/\"weak\"", true)] as [(String?, Bool)]
    )
    func testDownloadResumptionWarnsWithoutValidator(validator: String?, warns: Bool) async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_resume_warn_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }
        try Data("0123456789".utf8).write(to: destURL)

        let records = NIOLockedValueBox<[(Logger.Level, String)]>([])
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .partialContent,
                headers: ["Content-Range": "bytes 10-14/15"],
                body: ByteBuffer(string: "ABCDE")
            )
        )
        let client = NetSkeinClient.testing()
            .logger(Logger(label: "test") { _ in CapturingLogHandler(records: records) })
            .addStub(stub)
            .build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file.bin")

        try await executor.download(
            to: destURL.path,
            resumption: .ifPossible(validator: validator)
        )

        let warnings = records.withLockedValue { $0 }
            .filter { $0.0 == .warning && $0.1.contains("without a validator") }
        #expect(warnings.count == (warns ? 1 : 0))
    }

    @Test(
        "RequestExecutorTests: Verifies download resumption resets and overwrites when server returns 200 OK"
    )
    func testDownloadExecutionResumptionFallbackTo200OK() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_resume_200_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        // Existing file on disk
        try Data("OLD_DATA_TO_OVERWRITE".utf8).write(to: destURL)

        let replacementChunk = ByteBuffer(string: "NEW_FULL_FILE")
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .ok,
                headers: ["Content-Length": "13"],
                body: replacementChunk
            )
        )

        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file.bin")

        try await executor.download(
            to: destURL.path,
            resumption: .ifPossible(validator: "\"etag\"")
        )

        let fullFileString = try String(contentsOf: destURL, encoding: .utf8)
        #expect(fullFileString == "NEW_FULL_FILE")
    }

    @Test(
        "RequestExecutorTests: Verifies download truncates file and throws when receiving 416 Range Not Satisfiable"
    )
    func testDownloadExecutionRangeNotSatisfiable() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_416_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        try Data("SOME_INITIAL_DATA".utf8).write(to: destURL)

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/range-fail",
            outcome: .response(status: .rangeNotSatisfiable, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/range-fail",
            retryPolicy: .disabled
        )

        await #expect(throws: NetSkeinError.self) {
            try await executor.download(
                to: destURL.path,
                resumption: .ifPossible(validator: nil)
            )
        }

        // File must be cleared to 0 bytes
        let remainingSize =
            try FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64
        #expect(remainingSize == 0)
    }

    @Test(
        "RequestExecutorTests: Verifies download throws ioFailure when writing to an invalid filesystem path"
    )
    func testDownloadExecutionInvalidPathThrowsIOFailure() async {
        let impossiblePath = "/invalid_root_directory_netskein_test/output.bin"
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/download-io-fail",
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "data"))
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/download-io-fail",
            retryPolicy: .disabled
        )

        do {
            try await executor.download(to: impossiblePath)
            Issue.record("Expected download to throw .ioFailure for invalid path")
        } catch {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("RequestExecutorTests: Verifies retry backoff respects Retry-After header duration")
    func testSleepBetweenRetriesRespectsRetryAfterHeader() async throws {
        var failHeaders = HTTPHeaders()
        failHeaders.add(name: "Retry-After", value: "0")  // 0 seconds delta-seconds

        let stubFail = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-after") },
            outcome: .response(status: .tooManyRequests, headers: failHeaders, body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/retry-after") },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "OK"))
        )

        let client = NetSkeinClient.testing()
            .addStubs([stubFail, stubSuccess])
            .build()

        let policy = RetryPolicy(
            maxRetries: 1,
            backoff: .immediate,
            respectRetryAfterHeader: true
        ) { _ in true }

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/retry-after",
            retryPolicy: policy
        )

        let response = try await executor.send()
        #expect(response.status == .ok)
    }

    @Test(
        "RequestExecutorTests: Verifies download throws ioFailure when 206 append fails due to read-only file",
        .disabled(if: getuid() == 0, "Root ignores file permissions, as in Linux containers")
    )
    func testDownloadAppendHandleFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent(
            "test_readonly_append_\(UUID().uuidString).bin"
        )

        // Create file with 10 bytes so existingBytes > 0
        try Data("0123456789".utf8).write(to: destURL)

        // Lock file to read-only (0o444) so FileHandle(forWritingAtPath:) fails
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o444],
            ofItemAtPath: destURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: destURL.path
            )
            try? FileManager.default.removeItem(at: destURL)
        }

        var headers = HTTPHeaders()
        headers.add(name: "Content-Range", value: "bytes 10-14/15")
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .partialContent,
                headers: headers,
                body: ByteBuffer(string: "ABC")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/file.bin",
            retryPolicy: .disabled
        )

        do {
            try await executor.download(to: destURL.path, resumption: .ifPossible(validator: nil))
            Issue.record(
                "Expected download to throw .ioFailure when opening read-only file for append"
            )
        } catch {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies pre-existing file is truncated on attempt 0 when resumption is disabled"
    )
    func testDownloadClearsPreExistingFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_pre_existing_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        // Create file BEFORE calling execute
        try Data("OLD_FILE_BEFORE_RUN".utf8).write(to: destURL)

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/fresh-replace",
            outcome: .response(
                status: .ok,
                headers: ["Content-Length": "3"],
                body: ByteBuffer(string: "NEW")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/fresh-replace")

        try await executor.download(to: destURL.path, resumption: .disabled)

        let resultData = try String(contentsOf: destURL, encoding: .utf8)
        #expect(resultData == "NEW")
    }

    @Test(
        "RequestExecutorTests: a failed download removes its partial file unless it can resume it",
        arguments: [DownloadResumption.disabled, .onRetry]
    )
    func testFailedDownloadRemovesPartialFile(resumption: DownloadResumption) async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_failed_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let (client, _) = makeDroppingClient()
        let executor = makeExecutor(client: client, url: "https://api.example.com/drop")

        await #expect(throws: NetSkeinError.self) {
            try await executor.download(to: destURL.path, resumption: resumption)
        }

        #expect(!FileManager.default.fileExists(atPath: destURL.path))
    }

    @Test("RequestExecutorTests: a download to a directory fails without deleting the directory")
    func testFailedDownloadKeepsDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_directory_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let inside = directory.appendingPathComponent("keep.txt")
        try Data("KEEP".utf8).write(to: inside)
        defer { try? FileManager.default.removeItem(at: directory) }

        let client = NetSkeinClient.testing()
            .addStub(HTTPStub.get("https://api.example.com/file").text("BODY"))
            .build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file")

        await #expect(throws: NetSkeinError.self) {
            try await executor.download(to: directory.path)
        }

        #expect(try String(contentsOf: inside, encoding: .utf8) == "KEEP")
    }

    @Test("RequestExecutorTests: a failed download keeps its partial file to resume later")
    func testFailedDownloadKeepsResumableFile() async throws {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_failed_resumable_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let (client, _) = makeDroppingClient()
        let executor = makeExecutor(client: client, url: "https://api.example.com/drop")

        await #expect(throws: NetSkeinError.self) {
            try await executor.download(to: destURL.path, resumption: .ifPossible(validator: nil))
        }

        #expect(try String(contentsOf: destURL, encoding: .utf8) == "PART")
    }

    @Test("RequestExecutorTests: Verifies Last-Modified header is captured when ETag is absent")
    func testDownloadCapturesLastModified() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_last_mod_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        var headers = HTTPHeaders()
        headers.add(name: "Last-Modified", value: "Wed, 21 Oct 2026 07:28:00 GMT")

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file-with-date",
            outcome: .response(status: .ok, headers: headers, body: ByteBuffer(string: "payload"))
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file-with-date")

        try await executor.download(to: destURL.path, resumption: .onRetry)
        #expect(FileManager.default.fileExists(atPath: destURL.path))
    }

    @Test("RequestExecutorTests: Verifies download throws badStatus on 500 Internal Server Error")
    func testDownloadThrowsOn500Status() async {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_500_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/download-500",
            outcome: .response(status: .internalServerError, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/download-500",
            retryPolicy: .disabled
        )

        await #expect(throws: NetSkeinError.self) {
            try await executor.download(to: destURL.path)
        }
    }

    @Test("RequestExecutorTests: Verifies download execution retries on failure and recovers")
    func testDownloadExecutionRecoversViaRetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_download_retry_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let stubFail = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/download-retry") },
            outcome: .response(status: .gatewayTimeout, headers: [:], body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .GET,
            urlMatcher: { $0.contains("/download-retry") },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "SAVED"))
        )

        let client = NetSkeinClient.testing().addStubs([stubFail, stubSuccess]).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/download-retry",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        try await executor.download(to: destURL.path)
        let data = try String(contentsOf: destURL, encoding: .utf8)
        #expect(data == "SAVED")
    }

    @Test("RequestExecutorTests: Verifies download catches cancellation during body streaming")
    func testDownloadCancellationDuringStream() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_stream_cancel_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let taskBox = NIOLockedValueBox<Task<Void, any Error>?>(nil)

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/cancel-download",
            requestValidator: { _ in
                // Cancel the task right after request validation, before body streaming begins
                taskBox.withLockedValue { $0?.cancel() }
            },
            outcome: .response(
                status: .ok,
                headers: [:],
                body: ByteBuffer(string: "stream_payload")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/cancel-download",
            retryPolicy: .disabled
        )

        let task = Task {
            try await executor.download(to: destURL.path)
        }
        taskBox.withLockedValue { $0 = task }

        let result = await task.result
        switch result {
        case .success:
            Issue.record("Expected download to fail with cancellation error")
        case .failure(let error):
            let netError = try #require(error as? NetSkeinError)
            #expect(netError.kind == .cancelled)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies 206 without Content-Range derives total from Content-Length plus existing bytes"
    )
    func testDownloadPartialContentFallsBackToContentLength() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_resume_len_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        try Data("0123456789".utf8).write(to: destURL)

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .partialContent,
                headers: ["Content-Length": "5"],
                body: ByteBuffer(string: "ABCDE")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/file.bin")

        let reportedTotal = NIOLockedValueBox<Int64?>(nil)

        try await executor.download(
            to: destURL.path,
            resumption: .ifPossible(validator: nil),
            onProgress: { _, total in
                reportedTotal.withLockedValue { $0 = total }
            }
        )

        #expect(reportedTotal.withLockedValue { $0 } == 15)
        #expect(try String(contentsOf: destURL, encoding: .utf8) == "0123456789ABCDE")
    }

    @Test("RequestExecutorTests: Verifies empty response body produces an empty file on disk")
    func testDownloadEmptyBodyCreatesEmptyFile() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_empty_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/empty-file",
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/empty-file")

        try await executor.download(to: destURL.path)

        let size = try FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64
        #expect(size == 0)
    }

    @Test(
        "RequestExecutorTests: Verifies body stream failure mid-download is wrapped as networkFailure"
    )
    func testDownloadBodyStreamFailureThrowsNetworkFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_stream_drop_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let transport = StreamingHTTPClient(
            status: .ok,
            headers: [:],
            chunks: [ByteBuffer(string: "partial")],
            failure: MockStubOutageError()
        )
        let client = NetSkeinClient(
            transport: transport,
            logger: Logger(label: LoggerLabel.test)
        )
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/stream-drop",
            retryPolicy: .disabled
        )

        do {
            try await executor.download(to: destURL.path)
            Issue.record("Expected download to throw .networkFailure when the body stream fails")
        } catch {
            #expect(error.kind == .networkFailure)
            #expect(error.errorDescription?.contains("Network connection dropped") == true)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies filesystem error while seeking the download target is wrapped as ioFailure"
    )
    func testDownloadSeekFailureThrowsIOFailure() async throws {
        // A named pipe can be opened for writing but cannot be seeked, so seekToEnd() throws
        let fifo = try makeFIFOWithReader()
        defer {
            close(fifo.readerFD)
            unlink(fifo.path)
        }

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/file.bin",
            outcome: .response(
                status: .partialContent,
                headers: [:],
                body: ByteBuffer(string: "AB")
            )
        )
        let client = NetSkeinClient.testing().addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/file.bin",
            retryPolicy: .disabled
        )

        do {
            try await executor.download(to: fifo.path, resumption: .ifPossible(validator: nil))
            Issue.record("Expected download to throw .ioFailure when the target cannot be seeked")
        } catch {
            #expect(error.kind == .ioFailure)
            #expect(error.errorDescription?.contains("preparing download target") == true)
        }
    }

    @Test(
        "RequestExecutorTests: Verifies disk write failure while streaming chunks is wrapped as ioFailure"
    )
    func testDownloadChunkWriteFailureThrowsIOFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let destURL = tempDir.appendingPathComponent("test_write_fail_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let transport = StreamingHTTPClient(
            status: .ok,
            headers: [:],
            chunks: [ByteBuffer(string: "first"), ByteBuffer(string: "second")]
        )
        let client = NetSkeinClient(
            transport: transport,
            logger: Logger(label: LoggerLabel.test)
        )
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/write-fail",
            retryPolicy: .disabled
        )

        do {
            // After the first chunk lands, revoke write access so the second chunk's write fails
            try await executor.download(
                to: destURL.path,
                onProgress: { _, _ in
                    revokeWriteAccess(toOpenFileAt: destURL.path)
                }
            )
            Issue.record("Expected download to throw .ioFailure when writing a chunk fails")
        } catch {
            #expect(error.kind == .ioFailure)
            #expect(error.errorDescription?.contains("Failed writing chunk") == true)
        }
    }
}

// MARK: Request ID

extension RequestExecutorTests {
    @Test(
        "RequestExecutorTests: Verifies retries keep the request ID and separate calls get new ones"
    )
    func testRequestIDIsStableAcrossRetries() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_request_id_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let sentIDs = NIOLockedValueBox<[String]>([])
        let recordID: HTTPStub.Validator = { request in
            let id = request.headers.first(name: "X-Request-ID") ?? ""
            sentIDs.withLockedValue { $0.append(id) }
        }
        // Each call fails once and then succeeds, so every call makes two attempts
        let stubs = (0..<3)
            .flatMap { _ in
                [
                    HTTPStub(
                        method: .GET,
                        url: "https://api.example.com/request-id",
                        requestValidator: recordID,
                        outcome: .response(status: .serviceUnavailable, headers: [:])
                    ),
                    HTTPStub(
                        method: .GET,
                        url: "https://api.example.com/request-id",
                        requestValidator: recordID,
                        outcome: .response(
                            status: .ok,
                            headers: [:],
                            body: ByteBuffer(string: "ok")
                        )
                    ),
                ]
            }
        let client = NetSkeinClient.testing().addStubs(stubs).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/request-id",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        _ = try await executor.send()
        _ = try await executor.stream { _, _, _ in }
        try await executor.download(to: tempURL.path)

        let ids = sentIDs.withLockedValue { $0 }
        #expect(ids.count == 6)
        #expect(ids[0] == ids[1])
        #expect(ids[2] == ids[3])
        #expect(ids[4] == ids[5])
        #expect(Set([ids[0], ids[2], ids[4]]).count == 3)
    }
}

// MARK: - Middleware Execution

extension RequestExecutorTests {
    @Test(
        "RequestExecutorTests: Verifies middleware sees every retry attempt with its request ID and body"
    )
    func testMiddlewareContextPerAttempt() async throws {
        let stubFail = HTTPStub(
            method: .PUT,
            urlMatcher: { $0.contains("/middleware-context") },
            outcome: .response(status: .serviceUnavailable, headers: [:], body: nil)
        )
        let stubSuccess = HTTPStub(
            method: .PUT,
            urlMatcher: { $0.contains("/middleware-context") },
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStubs([stubFail, stubSuccess]).build()

        let seen = NIOLockedValueBox<
            [(attempt: Int, requestID: String, idMatches: Bool, body: RequestBodyDescription)]
        >([])
        let recorder = ClosureMiddleware { request, context, next in
            let idMatches = request.headers.first(name: "X-Request-ID") == context.requestID
            seen.withLockedValue {
                $0.append((context.attempt, context.requestID, idMatches, context.body))
            }
            return try await next(request)
        }

        let executor = makeExecutor(
            client: client,
            method: .PUT,
            url: "https://api.example.com/middleware-context",
            body: .bytes(ByteBuffer(string: "payload")),
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate),
            attemptMiddlewares: [recorder]
        )

        let response = try await executor.send()

        let records = seen.withLockedValue { $0 }
        let expectedBody = RequestBodyDescription.bytes(ByteBuffer(string: "payload"))
        #expect(response.status == .ok)
        #expect(records.map(\.attempt) == [0, 1])
        #expect(records.map(\.idMatches) == [true, true])
        #expect(Set(records.map(\.requestID)).count == 1)
        #expect(records.map(\.body) == [expectedBody, expectedBody])
    }

    @Test(
        "RequestExecutorTests: Verifies calling next twice re-sends a complete fresh file body"
    )
    func testMiddlewareResendGetsFreshBody() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_middleware_resend_\(UUID().uuidString).bin")
        try Data(repeating: 0x42, count: 100).write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let transport = BodyDrainingTransport()
        let client = NetSkeinClient(transport: transport, logger: Logger(label: LoggerLabel.test))
        let resend = ClosureMiddleware { request, _, next in
            _ = try await next(request)
            return try await next(request)
        }

        let executor = makeExecutor(
            client: client,
            method: .PUT,
            url: "https://api.example.com/upload",
            body: .file(path: tempURL.path, chunkSize: 32, onProgress: nil),
            retryPolicy: .disabled,
            attemptMiddlewares: [resend]
        )

        _ = try await executor.send()

        // A reused single-pass stream would deliver 100 bytes the first time and 0 the second
        #expect(transport.receivedBodySizes == [100, 100])
    }

    @Test(
        "RequestExecutorTests: Verifies a middleware failure is not retried as a network failure"
    )
    func testMiddlewareFailureIsNotRetried() async {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/middleware-failure",
            outcome: .response(status: .ok, headers: [:], body: nil)
        )
        let client = NetSkeinClient.testing().addStub(stub).build()

        let invocations = NIOLockedValueBox(0)
        let failing = ClosureMiddleware { _, _, _ in
            invocations.withLockedValue { $0 += 1 }
            throw MockStubOutageError()
        }

        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/middleware-failure",
            retryPolicy: .standard(maxRetries: 2, backoff: .immediate),
            attemptMiddlewares: [failing]
        )

        do {
            _ = try await executor.send()
            Issue.record("Expected execute() to throw .middlewareFailure")
        } catch {
            #expect(error.kind == .middlewareFailure)
        }
        #expect(invocations.withLockedValue { $0 } == 1)
    }

    @Test("RequestExecutorTests: Verifies middleware applies to streaming and download requests")
    func testMiddlewareAppliesToStreamAndDownload() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_middleware_download_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let validatedRequests = NIOLockedValueBox(0)
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/middleware-transfer",
            requestValidator: { request in
                #expect(request.headers.first(name: "X-Middleware") == "applied")
                validatedRequests.withLockedValue { $0 += 1 }
            },
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "data"))
        )
        let client = NetSkeinClient.testing().addStub(stub).build()

        let addHeader = ClosureMiddleware { request, _, next in
            var request = request
            request.headers.replaceOrAdd(name: "X-Middleware", value: "applied")
            return try await next(request)
        }
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/middleware-transfer",
            retryPolicy: .disabled,
            attemptMiddlewares: [addHeader]
        )

        _ = try await executor.stream { _, _, _ in }
        try await executor.download(to: tempURL.path)

        #expect(validatedRequests.withLockedValue { $0 } == 2)
        #expect(try String(contentsOf: tempURL, encoding: .utf8) == "data")
    }
}

// MARK: - Tracing

extension RequestExecutorTests {
    @Test("RequestExecutorTests: Verifies all retry attempts of a call are recorded in one span")
    func testTracingGroupsRetriesInOneSpan() async throws {
        let sentID = NIOLockedValueBox<String?>(nil)
        let stubs = [HTTPResponseStatus.serviceUnavailable, .ok]
            .map { status in
                HTTPStub(
                    method: .GET,
                    url: "https://api.example.com/traced",
                    requestValidator: { request in
                        sentID.withLockedValue { $0 = request.headers.first(name: "X-Request-ID") }
                    },
                    outcome: .response(status: status, headers: [:])
                )
            }
        let tracer = InMemoryTracer()
        let client = NetSkeinClient.testing().tracer(tracer).addStubs(stubs).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/traced",
            retryPolicy: .standard(maxRetries: 1, backoff: .immediate)
        )

        _ = try await executor.send()

        let spans = tracer.finishedSpans
        let span = try #require(spans.first)
        #expect(spans.count == 1)
        #expect(span.operationName == "NetSkein GET")
        #expect(span.kind == .internal)
        #expect(span.attributes.get("http.request.method") == .string("GET"))
        #expect(span.attributes.get("netskein.operation") == .string("send"))
        #expect(span.attributes.get("http.request.resend_count") == .int64(1))
        #expect(span.attributes.get("http.response.status_code") == .int64(200))
        #expect(
            span.attributes.get("netskein.request_id")
                == sentID.withLockedValue { $0 }.map { .string($0) }
        )
        #expect(span.errors.isEmpty)
        #expect(span.status == nil)
    }

    @Test("RequestExecutorTests: Verifies transport spans are created as children of the call span")
    func testTracingParentsTransportSpans() async throws {
        let tracer = InMemoryTracer()
        let client = NetSkeinClient(
            transport: SpanningTransport(tracer: tracer),
            tracer: tracer,
            logger: Logger(label: LoggerLabel.test)
        )
        let executor = makeExecutor(client: client, url: "https://api.example.com/traced")

        _ = try await executor.send()

        let spans = tracer.finishedSpans
        let callSpan = try #require(spans.first { $0.operationName == "NetSkein GET" })
        let transportSpan = try #require(spans.first { $0.operationName == "GET" })
        #expect(transportSpan.parentSpanID == callSpan.spanID)
        #expect(transportSpan.traceID == callSpan.traceID)
    }

    @Test("RequestExecutorTests: Verifies a failed call records the error on its span")
    func testTracingRecordsFailure() async {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/traced",
            outcome: .error(MockStubOutageError())
        )
        let tracer = InMemoryTracer()
        let client = NetSkeinClient.testing().tracer(tracer).addStub(stub).build()
        let executor = makeExecutor(
            client: client,
            url: "https://api.example.com/traced",
            retryPolicy: .disabled
        )

        await #expect(throws: NetSkeinError.self) { _ = try await executor.send() }

        let span = tracer.finishedSpans.first
        #expect(span?.errors.count == 1)
        #expect(span?.status?.code == .error)
        #expect(span?.attributes.get("http.response.status_code") == nil)
    }

    @Test("RequestExecutorTests: Verifies streaming and download calls are traced")
    func testTracingStreamAndDownload() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_tracing_download_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/traced",
            outcome: .response(status: .ok, headers: [:], body: ByteBuffer(string: "data"))
        )
        let tracer = InMemoryTracer()
        let client = NetSkeinClient.testing().tracer(tracer).addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/traced")

        _ = try await executor.stream { _, _, _ in }
        try await executor.download(to: tempURL.path)

        let spans = tracer.finishedSpans
        #expect(
            spans.map { $0.attributes.get("netskein.operation") } == [
                .string("stream"), .string("download"),
            ]
        )
        #expect(spans.allSatisfy { $0.attributes.get("http.response.status_code") == .int64(200) })
    }

    @Test("RequestExecutorTests: Verifies requests still succeed when tracing is disabled")
    func testTracingDisabled() async throws {
        let stub = HTTPStub(
            method: .GET,
            url: "https://api.example.com/untraced",
            outcome: .response(status: .ok, headers: [:])
        )
        let client = NetSkeinClient.testing().disableTracing().addStub(stub).build()
        let executor = makeExecutor(client: client, url: "https://api.example.com/untraced")

        let response = try await executor.send()

        #expect(client.tracer == nil)
        #expect(response.status == .ok)
    }
}

// MARK: - Test Factory Helpers

extension RequestExecutorTests {
    private func makeExecutor(
        client: NetSkeinClient,
        method: HTTPMethod = .GET,
        url: String,
        headers: HTTPHeaders = [:],
        body: BodySource = .none,
        attemptTimeout: TimeAmount = .seconds(30),
        callTimeout: TimeAmount? = nil,
        retryPolicy: RetryPolicy? = nil,
        maxResponseBytes: Int = 10 * 1024 * 1024,
        callMiddlewares: [any HTTPMiddleware] = [],
        attemptMiddlewares: [any HTTPMiddleware] = []
    ) -> RequestExecutor {
        RequestExecutor(
            client: client,
            method: method,
            url: url,
            headers: headers,
            body: body,
            callTimeout: callTimeout,
            attemptTimeout: attemptTimeout,
            retryPolicy: retryPolicy ?? client.retryPolicy,
            maxResponseBytes: maxResponseBytes,
            callMiddlewares: callMiddlewares,
            attemptMiddlewares: attemptMiddlewares
        )
    }

    /// A client whose only response sends `PART`, then drops the connection.
    private func makeDroppingClient() -> (NetSkeinClient, ChunkedTransport) {
        let transport = ChunkedTransport([
            .chunks([ByteBuffer(string: "PART")], failure: MockStubOutageError())
        ])
        let client = NetSkeinClient(
            transport: transport,
            retryPolicy: .disabled,
            tracer: nil,
            logger: Logger(label: LoggerLabel.test)
        )
        return (client, transport)
    }

    /// Creates a named pipe with a non-blocking reader attached, so writers can open it without blocking.
    private func makeFIFOWithReader() throws -> (path: String, readerFD: Int32) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_fifo_\(UUID().uuidString)").path
        try #require(mkfifo(path, 0o644) == 0)
        let readerFD = open(path, O_RDONLY | O_NONBLOCK)
        try #require(readerFD >= 0)
        return (path, readerFD)
    }

    /// Swaps the process's open write descriptor for `path` with a read-only one, so the next write fails.
    private func revokeWriteAccess(toOpenFileAt path: String) {
        let targetPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path

        for fd in 0..<getdtablesize() {
            guard
                let openPath = openFilePath(of: fd),
                URL(fileURLWithPath: openPath).resolvingSymlinksInPath().path == targetPath
            else { continue }

            let readOnlyFD = open(path, O_RDONLY)
            dup2(readOnlyFD, fd)
            close(readOnlyFD)
        }
    }

    /// The path of the file open at descriptor `fd`, or `nil` when none is.
    private func openFilePath(of fd: Int32) -> String? {
        #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
            return String(
                decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
        #else
            // Linux lists each open descriptor as a symbolic link to its file
            return try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)")
        #endif
    }
}

// MARK: - Streaming Mock Client

/// Serves a fixed response whose body is streamed chunk by chunk, optionally failing after the last chunk.
private struct StreamingHTTPClient: HTTPTransport {
    let status: HTTPResponseStatus
    let headers: HTTPHeaders
    let chunks: [ByteBuffer]
    var failure: (any Error & Sendable)? = nil
    let requestCount = NIOLockedValueBox(0)

    func execute(
        _ request: HTTPClientRequest,
        timeout: TimeAmount,
        logger: Logger?
    ) async throws -> HTTPClientResponse {
        requestCount.withLockedValue { $0 += 1 }
        let body = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish(throwing: failure)
        }
        return HTTPClientResponse(status: status, headers: headers, body: .stream(body))
    }

    func shutdown() async throws {}
}

// MARK: - Spanning Transport

/// Creates a span per request with the client's tracer, the way AsyncHTTPClient does.
private final class SpanningTransport: HTTPTransport {
    private let tracer: InMemoryTracer

    init(tracer: InMemoryTracer) {
        self.tracer = tracer
    }

    func execute(
        _ request: HTTPClientRequest,
        timeout: TimeAmount,
        logger: Logger?
    ) async throws -> HTTPClientResponse {
        let span = tracer.startSpan(request.method.rawValue, ofKind: .client)
        span.end()
        return HTTPClientResponse(status: .ok)
    }

    func shutdown() async throws {}
}

// MARK: - Body Draining Transport

/// Reads every request body to the end, recording how many bytes each request carried.
private final class BodyDrainingTransport: HTTPTransport {
    private let bodySizes = NIOLockedValueBox<[Int]>([])

    var receivedBodySizes: [Int] { bodySizes.withLockedValue { $0 } }

    func execute(
        _ request: HTTPClientRequest,
        timeout: TimeAmount,
        logger: Logger?
    ) async throws -> HTTPClientResponse {
        var size = 0
        if let body = request.body {
            for try await chunk in body { size += chunk.readableBytes }
        }
        bodySizes.withLockedValue { $0.append(size) }
        return HTTPClientResponse(status: .ok)
    }

    func shutdown() async throws {}
}
