import Foundation

/// Parses the date in a cookie's `Expires` attribute, following RFC 6265 section 5.1.1.
///
/// The algorithm is lenient on purpose: it finds a time, a day, a month and a year among the
/// date's tokens in any order, so it reads the formats servers actually send, such as
/// `Sun, 06 Nov 1994 08:49:37 GMT`, `Sunday, 06-Nov-94 08:49:37 GMT` and
/// `Sun Nov  6 08:49:37 1994`. The date is always read as UTC.
enum CookieDate {
    private static let months = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ]

    /// Returns the date in `text`, or `nil` when it isn't a valid cookie date.
    static func parse(_ text: String) -> Date? {
        var time: (hour: Int, minute: Int, second: Int)?
        var day: Int?
        var month: Int?
        var year: Int?

        for token in tokens(of: text) {
            if time == nil, let found = self.time(in: token) {
                time = found
            } else if day == nil, let found = leadingNumber(in: token, digits: 1...2) {
                day = found
            } else if month == nil, let found = self.month(in: token) {
                month = found
            } else if year == nil, let found = leadingNumber(in: token, digits: 2...4) {
                year = found
            }
        }

        guard let time, let day, let month, var year else { return nil }
        if (70...99).contains(year) { year += 1900 }
        if (0...69).contains(year) { year += 2000 }

        guard
            (1...31).contains(day),
            year >= 1601,
            time.hour <= 23,
            time.minute <= 59,
            time.second <= 59
        else { return nil }

        return utcDate(
            year: year,
            month: month,
            day: day,
            hour: time.hour,
            minute: time.minute,
            second: time.second
        )
    }

    /// Splits `text` at the delimiters RFC 6265 lists: tab, and the printable characters other
    /// than digits, letters and `:`.
    private static func tokens(of text: String) -> [Substring] {
        text.split { character in
            guard let ascii = character.asciiValue else { return false }
            return ascii == 0x09
                || (0x20...0x2F).contains(ascii)
                || (0x3B...0x40).contains(ascii)
                || (0x5B...0x60).contains(ascii)
                || (0x7B...0x7E).contains(ascii)
        }
    }

    /// `hh:mm:ss`, each part one or two digits, optionally followed by text that starts with a
    /// non-digit.
    private static func time(in token: Substring) -> (hour: Int, minute: Int, second: Int)? {
        var rest = token
        var parts: [Int] = []
        for index in 0..<3 {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard (1...2).contains(digits.count), let part = Int(digits) else { return nil }
            parts.append(part)
            rest = rest.dropFirst(digits.count)
            if index < 2 {
                guard rest.first == ":" else { return nil }
                rest = rest.dropFirst()
            }
        }
        return (parts[0], parts[1], parts[2])
    }

    /// The number at the start of `token` when it has `digits` digits and isn't followed by
    /// another digit.
    private static func leadingNumber(in token: Substring, digits: ClosedRange<Int>) -> Int? {
        let prefix = token.prefix { $0.isASCII && $0.isNumber }
        guard digits.contains(prefix.count) else { return nil }
        return Int(prefix)
    }

    /// The month whose three-letter name starts `token`, from 1 to 12.
    private static func month(in token: Substring) -> Int? {
        let name = token.prefix(3).lowercased()
        return months.firstIndex(of: name).map { $0 + 1 }
    }

    /// The UTC date with these fields, or `nil` when they don't form a real date, such as
    /// 30 February. `year` is at least 1601.
    private static func utcDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int
    ) -> Date? {
        let isLeapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let daysInMonth = [31, isLeapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= daysInMonth[month - 1] else { return nil }

        // Days since 1970-01-01 in the proleptic Gregorian calendar, counting years from March
        // so the leap day comes last
        let marchYear = month <= 2 ? year - 1 : year
        let era = marchYear / 400
        let yearOfEra = marchYear - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468

        let seconds = ((days * 24 + hour) * 60 + minute) * 60 + second
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
