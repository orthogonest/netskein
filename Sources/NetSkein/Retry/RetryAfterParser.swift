import Foundation
import NIOCore
import NIOHTTP1

enum RetryAfterParser {
    static func parseDelay(from headers: HTTPHeaders?, now: Date = .now) -> TimeAmount? {
        guard let retryAfter = headers?.first(name: "Retry-After") else { return nil }

        if let seconds = Int64(retryAfter), seconds >= 0 {
            return .seconds(seconds)
        }

        if let date = HTTPDate.parse(retryAfter) {
            // The server's own Date makes the wait independent of clock skew between the two
            // machines. Without one, the local clock is the best there is
            let reference = headers?.first(name: "Date").flatMap(HTTPDate.parse) ?? now
            let nanoseconds = date.timeIntervalSince(reference) * 1_000_000_000
            guard nanoseconds > 0 else { return .nanoseconds(0) }
            return .nanoseconds(nanoseconds < Double(Int64.max) ? Int64(nanoseconds) : .max)
        }

        return nil
    }
}
