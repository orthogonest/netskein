import Foundation
import NIOHTTP1

/// Reads and writes the date formats HTTP uses in headers such as `Date`, `Expires`,
/// `Last-Modified` and `Retry-After` (RFC 9110 §5.6.7).
enum HTTPDate {
    private static let imfFixdateParser = makeFormatter("EEE, dd MMM yyyy HH:mm:ss zzz")
    private static let asctimeParser = makeFormatter("EEE MMM d HH:mm:ss yyyy")

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    /// The only format a sender may generate: `Sun, 06 Nov 1994 08:49:37 GMT`.
    private static let imfFixdate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    /// The date in `value`, or `nil` when it isn't an HTTP date.
    ///
    /// It reads `Sun, 06 Nov 1994 08:49:37 GMT`, then the obsolete `Sunday, 06-Nov-94 08:49:37 GMT`
    /// and `Sun Nov  6 08:49:37 1994`, which recipients must still accept.
    static func parse(_ value: String) -> Date? {
        parse(value, now: .now)
    }

    /// Parses `value`, reading a two-digit year relative to `now`.
    ///
    /// RFC 9110 section 5.6.7: a two-digit year (the RFC 850 format) that appears more than 50
    /// years in the future means the most recent past year with the same last two digits.
    static func parse(_ value: String, now: Date) -> Date? {
        // asctime pads single-digit days with a second space
        let normalized = value.split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")

        if let date = imfFixdateParser.date(from: normalized) { return date }

        // Only an RFC 850 date has both a comma and dashes. Checking first keeps the common
        // invalid values, such as `Expires: 0` and `-1`, from building a formatter
        if normalized.contains(","), normalized.contains("-") {
            let formatter = makeFormatter("EEEE, dd-MMM-yy HH:mm:ss zzz")
            // A window of 100 years that starts 50 years before now ends 50 years after it
            formatter.twoDigitStartDate = now.addingTimeInterval(-50 * 365.2425 * 86_400)
            if let date = formatter.date(from: normalized) { return date }
        }

        return asctimeParser.date(from: normalized)
    }

    /// `date` in the format senders must use, such as `Sun, 06 Nov 1994 08:49:37 GMT`.
    static func string(from date: Date) -> String {
        imfFixdate.string(from: date)
    }
}

extension HTTPHeaders {
    /// Adds a `Date` set to `received` when there is none, as a recipient that stores a response
    /// must (RFC 9110 §6.6.1).
    mutating func addDateIfMissing(received: Date) {
        if !contains(name: "Date") {
            add(name: "Date", value: HTTPDate.string(from: received))
        }
    }
}
