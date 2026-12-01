import Foundation

/// A `Content-Range` value such as `bytes 200-1000/67589` (RFC 9110 section 14.4).
struct ContentRange: Equatable {
    /// The first byte the response carries.
    let first: Int64
    /// The last byte the response carries.
    let last: Int64
    /// The full length of the representation, or `nil` when the server sent `*`.
    let total: Int64?
}

enum ContentRangeParser {
    /// The range in a `Content-Range` value, or `nil` when it isn't `bytes first-last/total`.
    ///
    /// The value must use the `bytes` unit, have `first` no greater than `last`, and, when the
    /// total is known, have `last` below it. `bytes */5000`, the form of a `416`, has no range
    /// and returns `nil`.
    static func parseRange(from header: String?) -> ContentRange? {
        guard
            let header,
            let space = header.firstIndex(of: " "),
            header[..<space].lowercased() == "bytes"
        else { return nil }

        let spec = header[header.index(after: space)...]
            .split(
                separator: "/",
                omittingEmptySubsequences: false
            )
        guard spec.count == 2 else { return nil }

        let bounds = spec[0].split(separator: "-", omittingEmptySubsequences: false)
        guard
            bounds.count == 2,
            let first = number(bounds[0]),
            let last = number(bounds[1]),
            first <= last
        else { return nil }

        let totalText = spec[1].trimmingCharacters(in: .whitespaces)
        if totalText == "*" {
            return ContentRange(first: first, last: last, total: nil)
        }
        guard let total = number(Substring(totalText)), last < total else { return nil }
        return ContentRange(first: first, last: last, total: total)
    }

    /// A run of digits as a number, ignoring spaces around it.
    private static func number(_ text: Substring) -> Int64? {
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.allSatisfy({ "0"..."9" ~= $0 }) else { return nil }
        return Int64(digits)
    }
}
