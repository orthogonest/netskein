import Foundation
import NIOCore
import Testing

@testable import NetSkein

struct MultipartFormTests {
    @Test(
        "MultipartFormTests: Verifies explicit initialization holds correct inputs independent of builder"
    )
    func testPublicInitializerLayout() {
        let allocator = ByteBufferAllocator()
        var mockBuffer = allocator.buffer(capacity: 4)
        mockBuffer.writeString("data")

        let customBoundary = "CustomMockBoundary123"
        let parts = [
            MultipartForm.Part(
                name: "field",
                filename: nil,
                contentType: "text/plain",
                body: mockBuffer
            )
        ]

        let form = MultipartForm(boundary: customBoundary, parts: parts)

        #expect(form.boundary == customBoundary)
        #expect(form.parts.count == 1)
        #expect(form.parts[0].name == "field")
        #expect(form.parts[0].contentType == "text/plain")
    }

    @Test(
        "MultipartFormTests: Ensures estimatedLength perfectly matches manual byte size allocations"
    )
    func testEstimatedLengthPrecision() {
        let allocator = ByteBufferAllocator()
        var mockImageBuffer = allocator.buffer(capacity: 5)
        mockImageBuffer.writeBytes([0x01, 0x02, 0x03, 0x04, 0x05])

        let form = MultipartForm.builder()
            .text(name: "caption", value: "Hello")
            .file(
                name: "photo",
                filename: "test.jpg",
                contentType: "image/jpeg",
                body: mockImageBuffer
            )
            .build()

        let boundaryCount = form.boundary.utf8.count
        var expectedTotal = 0

        // Part 1: Text ("caption" -> "Hello")
        var part1Len = 4 + boundaryCount  // "--" + boundary + "\r\n"
        // "Content-Disposition: form-data; name=\"caption\"\r\n"
        part1Len += 41 + "caption".utf8.count
        part1Len += 2  // "\r\n" separator
        part1Len += 5  // "Hello".utf8.count
        part1Len += 2  // "\r\n"
        expectedTotal += part1Len

        // Part 2: File ("photo", "test.jpg", "image/jpeg" -> 5 bytes)
        var part2Len = 4 + boundaryCount  // "--" + boundary + "\r\n"
        // "Content-Disposition: form-data; name=\"photo\"; filename=\"test.jpg\"\r\n"
        part2Len += 54 + "photo".utf8.count + "test.jpg".utf8.count
        part2Len += 16 + "image/jpeg".utf8.count  // "Content-Type: image/jpeg\r\n"
        part2Len += 2  // "\r\n" separator
        part2Len += 5  // 5 bytes data
        part2Len += 2  // "\r\n"
        expectedTotal += part2Len

        // End Boundary
        expectedTotal += 6 + boundaryCount  // "--" + boundary + "--\r\n"

        #expect(form.estimatedLength == expectedTotal)
    }

    @Test(
        "MultipartFormTests: Verifies that serialized bytes perfectly match the formal multipart payload layout"
    )
    func testBytesSerializationPayloadLayout() throws {
        let allocator = ByteBufferAllocator()
        var mockFileBytes = allocator.buffer(capacity: 3)
        mockFileBytes.writeBytes([0x41, 0x42, 0x43])  // "ABC"

        let form = MultipartForm.builder()
            .text(name: "status", value: "active")
            .file(
                name: "document",
                filename: "doc.txt",
                contentType: "text/plain",
                body: mockFileBytes
            )
            .build()

        // Execute serialization
        var serializedBuffer = try form.bytes()
        let totalBytesGenerated = serializedBuffer.readableBytes

        // Extract full payload as String for human-readable layout assertion
        guard let payloadString = serializedBuffer.readString(length: totalBytesGenerated) else {
            Issue.record(
                "Failed to read string configuration out of serialized ByteBuffer container."
            )
            return
        }

        // Reconstruct expected raw layout based on boundary configuration
        let expectedPayload =
            "--\(form.boundary)\r\n" + "Content-Disposition: form-data; name=\"status\"\r\n"
            + "\r\n" + "active\r\n" + "--\(form.boundary)\r\n"
            + "Content-Disposition: form-data; name=\"document\"; filename=\"doc.txt\"\r\n"
            + "Content-Type: text/plain\r\n" + "\r\n" + "ABC\r\n" + "--\(form.boundary)--\r\n"

        #expect(payloadString == expectedPayload)
    }

    @Test(
        "MultipartFormTests: Ensures estimatedLength matches the actual readable bytes count of the serialized payload"
    )
    func testEstimatedLengthMatchesActualSerializedBytesCount() throws {
        let allocator = ByteBufferAllocator()
        var randomDataBuffer = allocator.buffer(capacity: 8)
        randomDataBuffer.writeBytes([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80])

        let form = MultipartForm.builder()
            .text(name: "notes", value: "Swift 6 Concurrency Safe Loops")
            .file(
                name: "payload",
                filename: "blob.bin",
                contentType: "application/octet-stream",
                body: randomDataBuffer
            )
            .build()

        let preCalculatedLength = form.estimatedLength
        let actualSerializedLength = try form.bytes().readableBytes

        #expect(preCalculatedLength == actualSerializedLength)
    }
}

struct MultipartFormBuilderTests {
    @Test(
        "MultipartFormBuilderTests: Ensures non-mutating chaining cleanly mutates isolated return instances without side-effects"
    )
    func testNonMutatingBuilderIsolation() {
        let baseBuilder = MultipartForm.builder()

        // Chaining creates independent stack allocations
        let firstDerivation = baseBuilder.text(name: "key1", value: "val1")
        let secondDerivation = firstDerivation.text(name: "key2", value: "val2")

        let form1 = firstDerivation.build()
        let form2 = secondDerivation.build()

        // Assert state propagation is fully isolated
        #expect(form1.parts.count == 1)
        #expect(form1.parts[0].name == "key1")

        #expect(form2.parts.count == 2)
        #expect(form2.parts[0].name == "key1")
        #expect(form2.parts[1].name == "key2")
    }

    @Test(
        "MultipartFormBuilderTests: Verifies text parts are accurately appended and text content matches"
    )
    func testTextPartBuilder() {
        let form = MultipartForm.builder()
            .text(name: "username", value: "swift_developer")
            .build()

        #expect(form.parts.count == 1)

        let textPart = form.parts[0]
        #expect(textPart.name == "username")
        #expect(textPart.filename == nil)
        #expect(textPart.contentType == nil)

        // Ensure string conversion matches original value
        guard case var .bytes(bodyBuffer) = textPart.content else {
            Issue.record("Expected a part held in memory")
            return
        }
        let stringContent = bodyBuffer.readString(length: bodyBuffer.readableBytes)
        #expect(stringContent == "swift_developer")
    }

    @Test(
        "MultipartFormBuilderTests: Verifies file parts are accurately appended with correct headers and bytes"
    )
    func testFilePartBuilder() {
        let allocator = ByteBufferAllocator()
        var mockFileBytes = allocator.buffer(capacity: 4)
        mockFileBytes.writeBytes([0x89, 0x50, 0x4E, 0x47])  // PNG Magic bytes

        let form = MultipartForm.builder()
            .file(
                name: "avatar",
                filename: "profile.png",
                contentType: "image/png",
                body: mockFileBytes
            )
            .build()

        #expect(form.parts.count == 1)

        let filePart = form.parts[0]
        #expect(filePart.name == "avatar")
        #expect(filePart.filename == "profile.png")
        #expect(filePart.contentType == "image/png")
        #expect(filePart.content == .bytes(ByteBuffer(bytes: [0x89, 0x50, 0x4E, 0x47])))
    }

    @Test(
        "MultipartFormBuilderTests: Allocates unique UUID-based boundary tokens across separate instances"
    )
    func testUniqueBoundaryGeneration() {
        let form1 = MultipartForm.builder().build()
        let form2 = MultipartForm.builder().build()

        #expect(form1.boundary != form2.boundary)
        #expect(form1.boundary.contains("NetSkeinBoundary-"))
    }
}

// MARK: - RFC 7578

extension MultipartFormTests {
    private func encoded(_ form: MultipartForm) -> String {
        String(buffer: form.memoryBytes())
    }

    @Test("MultipartFormTests: Verifies quotes and line breaks in names are percent-encoded")
    func testNameIsEscaped() {
        let form = MultipartForm.builder()
            .text(name: "a\"b\r\nc", value: "v")
            .build()

        #expect(encoded(form).contains("name=\"a%22b%0D%0Ac\"\r\n"))
    }

    @Test("MultipartFormTests: Verifies a filename cannot end the header or add a header")
    func testFilenameCannotInjectHeaders() {
        let form = MultipartForm.builder()
            .file(
                name: "f",
                filename: "x\"\r\nX-Evil: 1\r\n\r\n--b",
                contentType: "text/plain",
                body: ByteBuffer(string: "data")
            )
            .build()
        let text = encoded(form)

        #expect(text.contains("filename=\"x%22%0D%0AX-Evil: 1%0D%0A%0D%0A--b\"\r\n"))
        #expect(!text.contains("\r\nX-Evil"))
        #expect(text.components(separatedBy: "\r\n\r\n").count == 2)
    }

    @Test("MultipartFormTests: Verifies non-ASCII names and filenames are sent as UTF-8")
    func testNonASCIIIsKept() throws {
        let form = MultipartForm.builder()
            .file(
                name: "foto",
                filename: "café 写真.jpg",
                contentType: "image/jpeg",
                body: ByteBuffer(string: "x")
            )
            .build()

        #expect(encoded(form).contains("filename=\"café 写真.jpg\""))
        #expect(try form.estimatedLength == form.bytes().readableBytes)
    }

    @Test("MultipartFormTests: Verifies line breaks are removed from a content type")
    func testContentTypeCannotInjectHeaders() throws {
        let form = MultipartForm.builder()
            .file(
                name: "f",
                filename: "a.txt",
                contentType: "text/plain\r\nX-Evil: 1",
                body: ByteBuffer(string: "x")
            )
            .build()
        let text = encoded(form)

        #expect(text.contains("Content-Type: text/plainX-Evil: 1\r\n"))
        #expect(!text.contains("\r\nX-Evil"))
        #expect(try form.estimatedLength == form.bytes().readableBytes)
    }

    @Test("MultipartFormTests: Verifies the same name can be repeated for several values")
    func testRepeatedName() throws {
        let form = MultipartForm.builder()
            .text(name: "tag", value: "a")
            .text(name: "tag", value: "b")
            .build()
        let text = encoded(form)

        #expect(text.components(separatedBy: "name=\"tag\"").count == 3)
        #expect(try form.estimatedLength == form.bytes().readableBytes)
    }

    @Test(
        "MultipartFormTests: Verifies a valid custom boundary is kept",
        arguments: ["abc", "a b", "'()+_,-./:=?", String(repeating: "x", count: 70)]
    )
    func testValidBoundaryIsKept(boundary: String) {
        #expect(MultipartForm(boundary: boundary, parts: []).boundary == boundary)
    }

    @Test(
        "MultipartFormTests: Verifies an invalid boundary is replaced",
        arguments: [
            "", "ends with space ", "line\r\nbreak", "quo\"te", "semi;colon", "é",
            String(repeating: "x", count: 71),
        ]
    )
    func testInvalidBoundaryIsReplaced(boundary: String) {
        let form = MultipartForm(boundary: boundary, parts: [])

        #expect(form.boundary != boundary)
        #expect(form.boundary.hasPrefix("NetSkeinBoundary-"))
    }

    @Test("MultipartFormTests: Verifies the Content-Type quotes a boundary only when it must")
    func testContentTypeHeader() {
        #expect(
            MultipartForm(boundary: "abc-123", parts: []).contentTypeHeader
                == "multipart/form-data; boundary=abc-123"
        )
        #expect(
            MultipartForm(boundary: "a b:c", parts: []).contentTypeHeader
                == "multipart/form-data; boundary=\"a b:c\""
        )
    }
}

// MARK: - File Parts

extension MultipartFormTests {
    private func tempFile(_ content: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultipartFormTest_\(UUID().uuidString).txt")
        try Data(content.utf8).write(to: url)
        return url
    }

    @Test("MultipartFormTests: Verifies a file part defaults its filename and content type")
    func testFileFromPathDefaults() throws {
        let form = MultipartForm.builder()
            .file(name: "doc", atPath: "/tmp/report.pdf")
            .build()

        let part = try #require(form.parts.first)
        #expect(part.filename == "report.pdf")
        #expect(part.contentType == "application/octet-stream")
        #expect(part.content == .file(path: "/tmp/report.pdf"))
        #expect(form.hasFileParts)
    }

    @Test("MultipartFormTests: Verifies a form without file parts has none")
    func testMemoryFormHasNoFileParts() {
        let form = MultipartForm.builder().text(name: "a", value: "b").build()

        #expect(!form.hasFileParts)
    }

    @Test("MultipartFormTests: Verifies bytes() reads file parts and matches estimatedLength")
    func testBytesReadsFiles() throws {
        let file = try tempFile("file contents")
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder()
            .text(name: "title", value: "t")
            .file(name: "doc", filename: "a.txt", contentType: "text/plain", atPath: file.path)
            .build()
        let text = String(buffer: try form.bytes())

        #expect(
            text.contains(
                "filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\nfile contents\r\n"
            )
        )
        #expect(try form.estimatedLength == form.bytes().readableBytes)
    }

    @Test("MultipartFormTests: Verifies bytes() fails with ioFailure when a file is missing")
    func testBytesMissingFile() {
        let form = MultipartForm.builder()
            .file(name: "doc", atPath: "/tmp/netskein_missing_\(UUID().uuidString).bin")
            .build()

        do {
            _ = try form.bytes()
            Issue.record("Expected an ioFailure")
        } catch {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("MultipartFormTests: Verifies bytes() fails with ioFailure when a path is a directory")
    func testBytesUnreadableFile() {
        let form = MultipartForm.builder()
            .file(name: "doc", atPath: FileManager.default.temporaryDirectory.path)
            .build()

        do {
            _ = try form.bytes()
            Issue.record("Expected an ioFailure")
        } catch {
            #expect(error.kind == .ioFailure)
        }
    }

    @Test("MultipartFormTests: Verifies memoryBytes() leaves a file part empty")
    func testMemoryBytesSkipsFiles() throws {
        let file = try tempFile("file contents")
        defer { try? FileManager.default.removeItem(at: file) }

        let form = MultipartForm.builder()
            .file(name: "doc", filename: "a.txt", contentType: "text/plain", atPath: file.path)
            .build()
        let text = String(buffer: form.memoryBytes())

        #expect(!text.contains("file contents"))
        #expect(text.contains("filename=\"a.txt\"\r\nContent-Type: text/plain\r\n\r\n\r\n"))
    }

    @Test("MultipartFormTests: Verifies a missing file counts as 0 bytes in estimatedLength")
    func testEstimatedLengthMissingFile() {
        let missing = MultipartForm.builder()
            .file(name: "doc", filename: "a", contentType: "t", atPath: "/tmp/netskein_none.bin")
            .build()
        let empty = MultipartForm.builder()
            .file(name: "doc", filename: "a", contentType: "t", body: ByteBuffer())
            .build()

        #expect(missing.estimatedLength == empty.estimatedLength)
    }
}
