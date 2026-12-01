import AsyncHTTPClient
import Foundation
import Logging
import NIOCore
import NIOHTTP1

/// Writes a successful response to a file, resuming a partial file with `Range` requests
/// when the caller allows it.
struct DownloadOperation {
    let path: String
    let resumption: DownloadResumption
    /// Only `GET` requests can be resumed with `Range`.
    let canResume: Bool
    let onProgress: DownloadProgress?

    /// How much of the file already exists before the current attempt.
    private var existingBytes: Int64 = 0
    /// The strong validator of the bytes on disk, sent as `If-Range` when resuming.
    private var validator: String?
    /// The head of the response written to the file.
    private var writtenStatus: HTTPResponseStatus
    private var writtenHeaders: HTTPHeaders

    init(
        path: String,
        resumption: DownloadResumption,
        canResume: Bool,
        onProgress: DownloadProgress?
    ) {
        self.path = path
        self.resumption = resumption
        self.canResume = canResume
        self.onProgress = onProgress
        self.validator = resumption.ifRangeValidator
        self.writtenStatus = .ok
        self.writtenHeaders = [:]
    }
}

extension DownloadOperation {
    /// Empties a file left by an earlier download unless the caller asked to resume it.
    func discardStaleFile() {
        guard
            resumption == .disabled || resumption == .onRetry,
            FileManager.default.fileExists(atPath: path)
        else { return }
        FileManager.default.createFile(atPath: path, contents: nil)
    }

    /// Removes the file after the call failed, unless a later download can resume it. Without
    /// ``DownloadResumption/ifPossible(validator:)``, the next download replaces it anyway.
    func discardFailedFile() {
        if case .ifPossible = resumption { return }

        // Only a regular file can be this download's. A directory at `path` made the download
        // fail, and must not be deleted with it
        guard
            let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            attributes[.type] as? FileAttributeType == .typeRegular
        else { return }

        try? FileManager.default.removeItem(atPath: path)
    }

    private func resumableFileSize() -> Int64 {
        guard
            resumption != .disabled,
            let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attributes[.size] as? Int64
        else { return 0 }
        return size
    }

    /// Remembers the server's validator and rejects responses that cannot be written.
    ///
    /// - Returns: The range a `206` says it carries, or `nil` for any other response and for a
    ///   `206` without a `Content-Range`.
    private mutating func accept(
        _ response: HTTPClientResponse,
        logger: Logger
    ) throws(NetSkeinError) -> ContentRange? {
        validator = HTTPValidator(response.headers).ifRange

        // 416 Range Not Satisfiable: start the file over so the retry downloads it in full
        if response.status == .rangeNotSatisfiable {
            logger.warning("416 Range Not Satisfiable received. Truncating file to byte 0.")
            FileManager.default.createFile(atPath: path, contents: nil)
            validator = nil
            throw .badStatus(response.status)
        }

        guard response.status.code >= 200 && response.status.code < 300 else {
            throw .badStatus(response.status)
        }

        // RFC 9110 section 15.3.7: a 206 says which bytes it carries. Appending a body that
        // starts anywhere but where the file ends would corrupt the file. A 206 without
        // Content-Range is a server mistake that is still appended, as it has always been
        guard
            response.status == .partialContent,
            let contentRange = response.headers.first(name: "Content-Range")
        else { return nil }

        let expectedStart = existingBytes > 0 && canResume ? existingBytes : 0
        guard
            let range = ContentRangeParser.parseRange(from: contentRange),
            range.first == expectedStart
        else {
            logger.warning(
                """
                Content-Range \(contentRange) does not start at byte \(expectedStart). \
                Truncating file to byte 0.
                """
            )
            FileManager.default.createFile(atPath: path, contents: nil)
            validator = nil
            throw .custom(
                kind: .invalidPayload,
                message:
                    "The server sent Content-Range \(contentRange), but the download "
                    + "continues at byte \(expectedStart)."
            )
        }
        return range
    }

    /// Writes the body to the file: appending after a `206 Partial Content`, otherwise
    /// starting the file over.
    private func writeBody(
        of response: HTTPClientResponse,
        range: ContentRange?,
        logger: Logger
    ) async throws(NetSkeinError) {
        let fileHandle: FileHandle
        var receivedBytes: Int64
        let totalExpectedBytes: Int64?

        do {
            // Server accepted Range -> Append to existing bytes
            if response.status == .partialContent {
                guard let handle = FileHandle(forWritingAtPath: path) else {
                    throw NetSkeinError.custom(
                        kind: .ioFailure,
                        message: "Cannot open file handle for append: \(path)"
                    )
                }

                try handle.seekToEnd()
                fileHandle = handle
                receivedBytes = existingBytes

                let contentLength = response.headers.first(name: "Content-Length")
                    .flatMap(Int64.init)
                totalExpectedBytes = range?.total ?? contentLength.map { $0 + existingBytes }
            }
            // Server returned 200 OK -> Truncate/create fresh from byte 0
            else {
                guard
                    FileManager.default.createFile(atPath: path, contents: nil),
                    let handle = FileHandle(forWritingAtPath: path)
                else {
                    throw NetSkeinError.custom(
                        kind: .ioFailure,
                        message: "Cannot create file at: \(path)"
                    )
                }
                fileHandle = handle
                receivedBytes = 0
                totalExpectedBytes = response.headers.first(name: "Content-Length")
                    .flatMap(Int64.init)
            }
        } catch let error as NetSkeinError {
            throw error
        } catch {
            throw NetSkeinError.custom(
                kind: .ioFailure,
                message:
                    "Filesystem error while preparing download target: \(error.localizedDescription)",
                underlyingError: error
            )
        }

        defer {
            try? fileHandle.close()
        }

        // Stream the body chunks directly to disk
        do {
            for try await buffer in response.body {
                try checkCancellation()
                let chunkSize = Int64(buffer.readableBytes)

                do {
                    try buffer.withUnsafeReadableBytes { bytes in
                        guard let baseAddress = bytes.baseAddress, !bytes.isEmpty else { return }
                        let data = Data(
                            bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress),
                            count: bytes.count,
                            deallocator: .none
                        )
                        try fileHandle.write(contentsOf: data)
                    }
                } catch {
                    throw NetSkeinError.custom(
                        kind: .ioFailure,
                        message:
                            "Failed writing chunk to disk at \(path): \(error.localizedDescription)",
                        underlyingError: error
                    )
                }

                receivedBytes += chunkSize
                onProgress?(receivedBytes, totalExpectedBytes)
            }

            logger.info(
                "File download finished successfully. Total bytes: \(receivedBytes)"
            )
        } catch let error as NetSkeinError {
            throw error
        } catch {
            if Task.isCancelled { throw NetSkeinError.cancellation(error) }
            throw NetSkeinError.custom(
                kind: .networkFailure,
                message:
                    "Network connection dropped during file download: \(error.localizedDescription)",
                underlyingError: error
            )
        }
    }
}

extension DownloadOperation: RequestOperation {
    typealias Output = Void

    var name: String { "download" }
    var action: String { "Streaming download" }
    var isBuffered: Bool { false }
    /// A retry rewrites the file or resumes it where it stopped, so nothing is duplicated.
    var hasDeliveredData: Bool { false }

    /// Measures what is already on disk and, when possible, asks only for the missing bytes.
    mutating func prepareAttempt() -> AttemptSetup {
        existingBytes = resumableFileSize()

        // The file should hold the bytes the server stores, so ask for no compression. A
        // compressed response would be saved decompressed, its length would no longer match the
        // progress total, and a resumed Range would count compressed bytes in a decompressed file
        let defaults: HTTPHeaders = ["Accept-Encoding": "identity"]

        guard existingBytes > 0 && canResume else {
            return AttemptSetup(description: "file download", defaultHeaders: defaults)
        }

        var headers: HTTPHeaders = ["Range": "bytes=\(existingBytes)-"]
        var warning: String?
        if let validator {
            headers.add(name: "If-Range", value: validator)
        } else {
            warning =
                "Resuming download from byte \(existingBytes) without a validator. "
                + "If the file changed on the server, the result will mix two versions."
        }

        return AttemptSetup(
            description: "download resumption from byte \(existingBytes)",
            extraHeaders: headers,
            defaultHeaders: defaults,
            warning: warning
        )
    }

    /// Remembers the server's validator, rejects responses that cannot be written, and writes
    /// the rest.
    mutating func handle(_ response: HTTPClientResponse, logger: Logger) async throws -> Output {
        let range = try accept(response, logger: logger)
        try await writeBody(of: response, range: range, logger: logger)
        writtenStatus = response.status
        writtenHeaders = response.headers
    }

    /// The head of the response written to the file. Its body is already on disk.
    func response(for output: Output) -> HTTPClientResponse {
        HTTPClientResponse(status: writtenStatus, headers: writtenHeaders)
    }
}
