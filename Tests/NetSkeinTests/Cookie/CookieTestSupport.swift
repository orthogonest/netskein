import Foundation

/// The URL for `string`, which a test writes as a literal. Stops the test when it isn't one.
func testURL(_ string: String) -> URL {
    guard let url = URL(string: string) else {
        preconditionFailure("Not a valid URL: \(string)")
    }
    return url
}

/// The UTC date with these fields. Stops the test when they don't form a date.
func testUTCDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let components = DateComponents(year: year, month: month, day: day, hour: hour)
    guard let date = calendar.date(from: components) else {
        preconditionFailure("Not a valid date: \(year)-\(month)-\(day)")
    }
    return date
}
