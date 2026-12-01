import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// A `multipart/form-data` body, for sending text fields and files together, as an HTML form
/// with a file input does.
///
/// Build one with ``builder()``, then attach it with ``NetSkeinRequest/multipart(_:chunkSize:onProgress:)``:
///
/// ```swift
/// let form = MultipartForm.builder()
///     .text(name: "title", value: "Holiday")
///     .file(name: "photo", filename: "beach.jpg", contentType: "image/jpeg", body: photo)
///     .build()
///
/// try await client.post("https://api.example.com/photos")
///     .multipart(form)
///     .send()
/// ```
///
/// Parts are sent in the order you add them. A form made only of text and in-memory files is held
/// in memory. To send a large file without loading it, add it with
/// ``Builder/file(name:filename:contentType:atPath:)``: the file is then read in chunks while the
/// form is sent.
///
/// ```swift
/// let form = MultipartForm.builder()
///     .text(name: "title", value: "Holiday")
///     .file(name: "video", contentType: "video/mp4", atPath: "/path/to/holiday.mp4")
///     .build()
/// ```
///
/// The form follows RFC 7578. In a part's header, `"`, CR and LF in a name or filename are
/// percent-encoded as `%22`, `%0D` and `%0A`, as HTML forms do, and CR and LF are removed from a
/// content type. A part can't add headers or end early this way.
///
/// To send several values under one name, such as a list of files, add a part for each with the
/// same name. RFC 7578 section 4.3 replaces nested `multipart/mixed` parts with that.
///
/// ## Topics
///
/// ### Building a Form
///
/// - ``builder()``
/// - ``Builder``
/// - ``init(boundary:parts:)``
///
/// ### Reading the Form
///
/// - ``Part``
/// - ``bytes()``
/// - ``estimatedLength``
public struct MultipartForm: Sendable, Equatable {
    /// One field of a form: a text value or a file.
    public struct Part: Sendable, Equatable {
        /// Where a part's bytes come from.
        public enum Content: Sendable, Equatable {
            /// The bytes are held in memory.
            case bytes(ByteBuffer)
            /// The bytes are read from the file at `path` while the form is sent.
            case file(path: String)
        }

        /// The field name, as in `<input name="photo">`.
        public let name: String

        /// The file's name as the server sees it, or `nil` for a text field.
        public let filename: String?

        /// The file's media type, such as `image/jpeg`, or `nil` for a text field.
        public let contentType: String?

        /// The field's value or the file's contents.
        public let content: Content

        init(name: String, filename: String?, contentType: String?, content: Content) {
            self.name = name
            self.filename = filename
            self.contentType = contentType
            self.content = content
        }

        init(name: String, filename: String?, contentType: String?, body: ByteBuffer) {
            self.init(
                name: name,
                filename: filename,
                contentType: contentType,
                content: .bytes(body)
            )
        }
    }

    /// Collects parts, then creates the ``MultipartForm``.
    ///
    /// Each method returns a changed copy, so you can chain them and finish with ``build()``.
    public struct Builder: Sendable {
        private let boundary: String
        private var parts: [MultipartForm.Part]

        /// Creates an empty builder with a random boundary.
        ///
        /// ``MultipartForm/builder()`` does the same and reads better in a chain.
        public init() {
            boundary = MultipartForm.makeBoundary()
            parts = []
        }
    }

    /// Separates the parts, so it must not appear in any part's body.
    let boundary: String
    let parts: [Part]

    /// Creates a form from a boundary and parts.
    ///
    /// ``builder()`` is simpler: it picks a boundary that can't appear in your data.
    ///
    /// - Parameters:
    ///   - boundary: The line that separates parts. It must not appear in any part's body, and
    ///     RFC 2046 limits it to 1 to 70 letters, digits, spaces and the characters
    ///     `'()+_,-./:=?`, not ending in a space. A boundary that breaks these rules is replaced
    ///     with a random one, because it would make the request invalid.
    ///   - parts: The parts, in the order they're sent.
    public init(
        boundary: String,
        parts: [Part]
    ) {
        self.boundary = Self.isValid(boundary: boundary) ? boundary : Self.makeBoundary()
        self.parts = parts
    }

    /// Returns a builder for adding parts, then creating the form with ``Builder/build()``.
    public static func builder() -> Builder { Builder() }
}

extension MultipartForm {
    /// The size of the encoded form in bytes, computed without encoding it.
    ///
    /// The size of a file added with ``Builder/file(name:filename:contentType:atPath:)`` is read
    /// from disk when you ask, and counts as 0 when the file can't be read.
    public var estimatedLength: Int {
        var total = 0
        for part in parts {
            total += 4 + boundary.utf8.count  // "--" + boundary + "\r\n"
            total += Self.headers(of: part).utf8.count
            total += 2  // "\r\n" header and body part separator
            total += Self.size(of: part.content)  // Payload part size
            total += 2  // "\r\n"
        }
        total += 6 + boundary.utf8.count  // "--" + boundary + "--\r\n"
        return total
    }

    /// Whether any part is read from a file while the form is sent.
    var hasFileParts: Bool {
        parts.contains { part in
            if case .file = part.content { return true }
            return false
        }
    }

    /// Encodes the form as the bytes of a `multipart/form-data` body.
    ///
    /// ``NetSkeinRequest/multipart(_:chunkSize:onProgress:)`` calls this for a form without file
    /// parts. Files added with ``Builder/file(name:filename:contentType:atPath:)`` are read
    /// completely, so call this only when you need the whole body in memory.
    ///
    /// - Returns: The encoded body.
    /// - Throws: ``NetSkeinError/Kind/ioFailure`` when a file part can't be read.
    public func bytes() throws(NetSkeinError) -> ByteBuffer {
        var contents: [ByteBuffer] = []
        for part in parts {
            switch part.content {
            case let .bytes(buffer): contents.append(buffer)
            case let .file(path): contents.append(try Self.contents(ofFileAtPath: path))
            }
        }
        return encoded(contents: contents)
    }

    /// The encoded form for one without file parts, which can't fail. A file part is left empty.
    func memoryBytes() -> ByteBuffer {
        encoded(
            contents: parts.map { part in
                if case let .bytes(buffer) = part.content { return buffer }
                return ByteBuffer()
            }
        )
    }

    private func encoded(contents: [ByteBuffer]) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: estimatedLength)

        for (part, content) in zip(parts, contents) {
            var content = content
            buffer.writeString("--\(boundary)\r\n")
            buffer.writeString(Self.headers(of: part))
            buffer.writeString("\r\n")
            buffer.writeBuffer(&content)
            buffer.writeString("\r\n")
        }

        buffer.writeString("--\(boundary)--\r\n")
        return buffer
    }
}

// MARK: - RFC 7578 and RFC 2046

extension MultipartForm {
    /// The `Content-Type` header value for this form's body.
    var contentTypeHeader: String {
        let isToken = boundary.utf8.allSatisfy { Self.tokenCharacters.contains($0) }
        return "multipart/form-data; boundary=" + (isToken ? boundary : "\"\(boundary)\"")
    }

    private static let tokenCharacters = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~".utf8
    )

    /// RFC 2046 section 5.1.1: `bchars`, with a space allowed except at the end.
    private static let boundaryCharacters = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'()+_,-./:=? ".utf8
    )

    static func makeBoundary() -> String {
        let uniqueID = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return "NetSkeinBoundary-\(uniqueID)"
    }

    static func isValid(boundary: String) -> Bool {
        (1...70).contains(boundary.utf8.count)
            && boundary.utf8.last != UInt8(ascii: " ")
            && boundary.utf8.allSatisfy { boundaryCharacters.contains($0) }
    }

    /// The size of `content` in bytes, or 0 for a file that can't be read.
    static func size(of content: Part.Content) -> Int {
        switch content {
        case let .bytes(buffer):
            return buffer.readableBytes
        case let .file(path):
            let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int
            return size ?? 0
        }
    }

    static func contents(ofFileAtPath path: String) throws(NetSkeinError) -> ByteBuffer {
        do {
            return ByteBuffer(bytes: try Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            throw .custom(
                kind: .ioFailure,
                message: "Unable to read file at path: \(path)",
                underlyingError: error
            )
        }
    }

    /// The header lines of `part`, each ending in CRLF, without the blank line after them.
    static func headers(of part: Part) -> String {
        var headers = "Content-Disposition: form-data; name=\"\(escaped(part.name))\""
        if let filename = part.filename {
            headers += "; filename=\"\(escaped(filename))\""
        }
        headers += "\r\n"
        if let contentType = part.contentType {
            headers += "Content-Type: \(withoutLineBreaks(contentType))\r\n"
        }
        return headers
    }

    /// RFC 7578 section 4.2 and the HTML rule it points to: `"`, CR and LF can't appear in a
    /// quoted parameter, so they're percent-encoded.
    private static func escaped(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "%22"
            case "\r": result += "%0D"
            case "\n": result += "%0A"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func withoutLineBreaks(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
    }
}

extension MultipartForm.Builder {
    /// Adds a text field.
    ///
    /// - Parameters:
    ///   - name: The field name.
    ///   - value: The field's value, sent as UTF-8.
    /// - Returns: A copy of the builder with the field added.
    @discardableResult
    public func text(name: String, value: String) -> Self {
        let allocator = ByteBufferAllocator()
        var buffer = allocator.buffer(capacity: value.utf8.count)
        buffer.writeString(value)

        var copy = self
        copy.parts.append(
            MultipartForm.Part(name: name, filename: nil, contentType: nil, body: buffer)
        )
        return copy
    }

    /// Adds a file.
    ///
    /// - Parameters:
    ///   - name: The field name.
    ///   - filename: The file's name as the server sees it, such as `beach.jpg`.
    ///   - contentType: The file's media type, such as `image/jpeg`.
    ///   - body: The file's contents.
    /// - Returns: A copy of the builder with the file added.
    @discardableResult
    public func file(
        name: String,
        filename: String,
        contentType: String,
        body: ByteBuffer
    ) -> Self {
        var copy = self
        copy.parts.append(
            MultipartForm.Part(
                name: name,
                filename: filename,
                contentType: contentType,
                body: body
            )
        )
        return copy
    }

    /// Adds a file that is read from disk while the form is sent, instead of loaded into memory.
    ///
    /// The file is opened for each attempt, so a retry sends it again from the start. Nothing is
    /// checked here: a path that doesn't exist, or a file that can't be read, fails the request
    /// when it's sent, with ``NetSkeinError/Kind/ioFailure``.
    ///
    /// - Parameters:
    ///   - name: The field name.
    ///   - filename: The file's name as the server sees it (default: the last component of
    ///     `path`).
    ///   - contentType: The file's media type (default: `application/octet-stream`).
    ///   - path: The path of the file.
    /// - Returns: A copy of the builder with the file added.
    @discardableResult
    public func file(
        name: String,
        filename: String? = nil,
        contentType: String = "application/octet-stream",
        atPath path: String
    ) -> Self {
        var copy = self
        copy.parts.append(
            MultipartForm.Part(
                name: name,
                filename: filename ?? URL(fileURLWithPath: path).lastPathComponent,
                contentType: contentType,
                content: .file(path: path)
            )
        )
        return copy
    }

    /// Creates the form with the parts added so far.
    public func build() -> MultipartForm {
        MultipartForm(boundary: boundary, parts: parts)
    }
}
