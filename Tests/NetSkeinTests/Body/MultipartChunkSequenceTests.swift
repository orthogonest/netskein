import Foundation
import NIOConcurrencyHelpers
import NIOCore
import Testing

@testable import NetSkein

struct MultipartChunkSequenceTests {
    private func tempFile(_ content: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultipartChunkSequenceTest_\(UUID().uuidString).bin")
        try content.write(to: url)
        return url
    }

    private func collect(_ sequence: MultipartChunkSequence) async throws -> [ByteBuffer] {
        var chunks: [ByteBuffer] = []
        for try await chunk in sequence { chunks.append(chunk) }
        return chunks
    }

    private func joined(_ chunks: [ByteBuffer]) -> Data {
        chunks.reduce(into: Data()) { $0.append(contentsOf: $1.readableBytesView) }
    }
}

// MARK: - Content

extension MultipartChunkSequenceTests {
    @Test(
        "MultipartChunkSequenceTests: Verifies the chunks add up to the bytes() encoding",
        arguments: [1, 7, 64, 4096]
    )
    func testChunksMatchEncodedForm(chunkSize: Int) async throws {
        let content = Data((0..<100).map { UInt8($0) })
        let file = try tempFile(content)
        let empty = try tempFile(Data())
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: empty)
        }

        let form = MultipartForm.builder()
            .text(name: "title", value: "Holiday")
            .file(name: "video", contentType: "video/mp4", atPath: file.path)
            .file(name: "nothing", atPath: empty.path)
            .file(
                name: "thumb",
                filename: "t.png",
                contentType: "image/png",
                body: ByteBuffer(bytes: [1, 2, 3])
            )
            .build()
        let expected = try form.bytes()

        let sequence = try MultipartChunkSequence(
            form: form,
            chunkSize: chunkSize,
            onProgress: nil
        )
        let chunks = try await collect(sequence)

        #expect(joined(chunks) == Data(expected.readableBytesView))
        #expect(sequence.totalLength == Int64(expected.readableBytes))
        #expect(Int64(form.estimatedLength) == sequence.totalLength)
    }

    @Test("MultipartChunkSequenceTests: Verifies a file is read one chunk at a time")
    func testFileChunkSize() async throws {
        let file = try tempFile(Data(repeating: 0x41, count: 25))
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let chunks = try await collect(
            try MultipartChunkSequence(form: form, chunkSize: 10, onProgress: nil)
        )

        let fileChunks = chunks.filter { $0.readableBytesView.allSatisfy { $0 == 0x41 } }
        #expect(fileChunks.map(\.readableBytes) == [10, 10, 5])
    }

    @Test("MultipartChunkSequenceTests: Verifies a chunk size below 1 is raised to 1")
    func testChunkSizeIsAtLeastOne() throws {
        let form = MultipartForm.builder().text(name: "a", value: "b").build()

        #expect(
            try MultipartChunkSequence(form: form, chunkSize: 0, onProgress: nil).chunkSize == 1
        )
    }

    @Test("MultipartChunkSequenceTests: Verifies each iteration starts every file from the start")
    func testIterationsRestart() async throws {
        let file = try tempFile(Data("0123456789".utf8))
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let first = try await collect(
            try MultipartChunkSequence(form: form, chunkSize: 4, onProgress: nil)
        )
        let second = try await collect(
            try MultipartChunkSequence(form: form, chunkSize: 4, onProgress: nil)
        )

        #expect(joined(first) == joined(second))
    }
}

// MARK: - Progress

extension MultipartChunkSequenceTests {
    @Test("MultipartChunkSequenceTests: Verifies progress counts accepted bytes of the whole body")
    func testProgress() async throws {
        let file = try tempFile(Data(repeating: 0x42, count: 50))
        defer { try? FileManager.default.removeItem(at: file) }

        let events = NIOLockedValueBox<[(sent: Int64, total: Int64)]>([])
        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let sequence = try MultipartChunkSequence(
            form: form,
            chunkSize: 20,
            onProgress: { sent, total in events.withLockedValue { $0.append((sent, total)) } }
        )

        var iterator = sequence.makeAsyncIterator()
        #expect(events.withLockedValue { $0 }.isEmpty)
        _ = try await iterator.next()
        // The first chunk was handed out but not yet accepted
        #expect(events.withLockedValue { $0 }.isEmpty)
        while try await iterator.next() != nil {}

        let recorded = events.withLockedValue { $0 }
        #expect(recorded.map(\.sent) == recorded.map(\.sent).sorted())
        #expect(recorded.last?.sent == sequence.totalLength)
        #expect(recorded.allSatisfy { $0.total == sequence.totalLength })
    }
}

// MARK: - Failures

extension MultipartChunkSequenceTests {
    @Test("MultipartChunkSequenceTests: Verifies a missing file fails with ioFailure")
    func testMissingFile() throws {
        let existing = try tempFile(Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: existing) }

        // The first file is already open when the second one fails, and must be closed again
        let form = MultipartForm.builder()
            .file(name: "a", atPath: existing.path)
            .file(name: "b", atPath: "/tmp/netskein_missing_\(UUID().uuidString).bin")
            .build()

        do {
            _ = try MultipartChunkSequence(form: form, chunkSize: 8, onProgress: nil)
            Issue.record("Expected an ioFailure")
        } catch {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("MultipartChunkSequenceTests: Verifies a file that shrinks while sending fails")
    func testFileShrinks() async throws {
        let file = try tempFile(Data(repeating: 0x43, count: 100))
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let sequence = try MultipartChunkSequence(form: form, chunkSize: 10, onProgress: nil)

        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 5)
        try writer.close()

        do {
            _ = try await collect(sequence)
            Issue.record("Expected an ioFailure")
        } catch let error as NetSkeinError {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("MultipartChunkSequenceTests: Verifies a failed read closes the file and fails")
    func testReadFailure() async throws {
        let file = try tempFile(Data(repeating: 0x44, count: 30))
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let sequence = try MultipartChunkSequence(form: form, chunkSize: 10, onProgress: nil)

        // Closing the handle behind the sequence's back makes the next read throw
        for case let .file(handle, _) in sequence.segments { try handle.close() }

        do {
            _ = try await collect(sequence)
            Issue.record("Expected an ioFailure")
        } catch let error as NetSkeinError {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("MultipartChunkSequenceTests: Verifies a cancelled task stops the sequence")
    func testCancellation() async throws {
        let file = try tempFile(Data(repeating: 0x45, count: 30))
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder().file(name: "f", atPath: file.path).build()
        let sequence = try MultipartChunkSequence(form: form, chunkSize: 10, onProgress: nil)

        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await collect(sequence)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
