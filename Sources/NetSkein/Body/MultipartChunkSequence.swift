import Foundation
import NIOCore

/// A multipart form as a sequence of chunks: each part's header, its bytes, and the closing
/// boundary. Parts that come from files are read a chunk at a time while the transport pulls.
///
/// Files are opened when the sequence is created, so a new sequence for each attempt starts
/// every file from the beginning, and `totalLength` always matches what the sequence yields.
struct MultipartChunkSequence: Sendable {
    enum Segment: Sendable {
        case bytes(ByteBuffer)
        case file(handle: FileHandle, size: Int64)
    }

    let segments: [Segment]
    let chunkSize: Int
    let totalLength: Int64
    let onProgress: UploadProgress?
}

extension MultipartChunkSequence {
    /// Opens the files of `form` and lays out its segments.
    ///
    /// - Throws: ``NetSkeinError/Kind/ioFailure`` when a file can't be opened.
    init(
        form: MultipartForm,
        chunkSize: Int,
        onProgress: UploadProgress?
    ) throws(NetSkeinError) {
        var segments: [Segment] = []
        var totalLength: Int64 = 0

        func add(_ text: String) {
            add(ByteBuffer(string: text))
        }

        func add(_ buffer: ByteBuffer) {
            totalLength += Int64(buffer.readableBytes)
            segments.append(.bytes(buffer))
        }

        func add(path: String) throws(NetSkeinError) {
            let file = try FileChunkSequence(path: path, chunkSize: 1, onProgress: nil)
            totalLength += file.fileSize
            segments.append(.file(handle: file.fileHandle, size: file.fileSize))
        }

        do {
            for part in form.parts {
                add("--\(form.boundary)\r\n" + MultipartForm.headers(of: part) + "\r\n")

                switch part.content {
                case let .bytes(buffer):
                    add(buffer)

                case let .file(path):
                    try add(path: path)
                }

                add("\r\n")
            }

            add("--\(form.boundary)--\r\n")
        } catch {
            Self.closeFiles(in: segments)
            throw error
        }

        self.init(
            segments: segments,
            chunkSize: Swift.max(1, chunkSize),
            totalLength: totalLength,
            onProgress: onProgress
        )
    }

    fileprivate static func closeFiles(in segments: [Segment]) {
        for case let .file(handle, _) in segments {
            try? handle.close()
        }
    }
}

extension MultipartChunkSequence: AsyncSequence {
    typealias Element = ByteBuffer

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(sequence: self)
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        let sequence: MultipartChunkSequence

        private var index = 0
        /// The bytes still to read from the current file, or `nil` before it's started.
        private var remainingInFile: Int64?
        private var sentBytes: Int64 = 0
        private var pendingBytes: Int64 = 0

        init(sequence: MultipartChunkSequence) {
            self.sequence = sequence
        }

        mutating func next() async throws -> ByteBuffer? {
            // Being asked for another chunk means the transport accepted the previous one
            if pendingBytes > 0 {
                sentBytes += pendingBytes
                pendingBytes = 0
                sequence.onProgress?(sentBytes, sequence.totalLength)
            }

            do {
                try Task.checkCancellation()
            } catch {
                close()
                throw error
            }

            while index < sequence.segments.count {
                switch sequence.segments[index] {
                case let .bytes(buffer):
                    index += 1
                    pendingBytes = Int64(buffer.readableBytes)
                    return buffer

                case let .file(handle, size):
                    let remaining = remainingInFile ?? size
                    if remaining == 0 {
                        try? handle.close()
                        index += 1
                        remainingInFile = nil
                        continue
                    }

                    let chunk = try read(from: handle, upTo: remaining)
                    remainingInFile = remaining - Int64(chunk.readableBytes)
                    pendingBytes = Int64(chunk.readableBytes)
                    return chunk
                }
            }

            return nil
        }

        /// Reads the next chunk of a file. A file that ends early would make the body shorter
        /// than the `Content-Length` already promised, so that fails the request.
        private func read(from handle: FileHandle, upTo remaining: Int64) throws -> ByteBuffer {
            let count = Int(Swift.min(Int64(sequence.chunkSize), remaining))
            let data: Data?
            do {
                data = try handle.read(upToCount: count)
            } catch {
                close()
                throw NetSkeinError.custom(
                    kind: .ioFailure,
                    message: "Failed reading upload file chunk: \(error.localizedDescription)",
                    underlyingError: error
                )
            }

            guard let data, !data.isEmpty else {
                close()
                throw NetSkeinError.custom(
                    kind: .ioFailure,
                    message: "An upload file ended early. It changed while the form was sent."
                )
            }

            return ByteBuffer(bytes: data)
        }

        private func close() {
            MultipartChunkSequence.closeFiles(in: sequence.segments)
        }
    }
}
