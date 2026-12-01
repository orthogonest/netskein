import AsyncHTTPClient
import Foundation
import NIOHTTP1

/// Sends the jar's cookies for the request's URL and stores the cookies the response sets.
///
/// The client adds it ahead of every other middleware when a ``CookieJar`` is configured, so
/// later middleware, such as ``CurlLoggingMiddleware``, sees the `Cookie` header.
struct CookieMiddleware: HTTPMiddleware {
    let jar: any CookieJar

    func intercept(
        _ request: RequestHead,
        context: MiddlewareContext,
        next: Next
    ) async throws -> HTTPClientResponse {
        guard let url = URL(string: request.url), url.host?.isEmpty == false else {
            return try await next(request)
        }

        var request = request
        if let header = await jar.cookies(for: url).header {
            request.headers.replaceOrAdd(name: "Cookie", value: header)
        }

        let response = try await next(request)

        let now = Date.now
        let received = response.headers["Set-Cookie"]
            .compactMap {
                SetCookieParser.parse($0, from: url, at: now)
            }

        if !received.isEmpty {
            await jar.store(received, from: url)
        }

        return response
    }
}

extension [Cookie] {
    /// The `Cookie` header for `cookies`, following RFC 6265 section 5.4: longer paths first,
    /// then older cookies first. `nil` when there are none.
    var header: String? {
        guard !isEmpty else { return nil }
        return sorted { lhs, rhs in
            lhs.path.count != rhs.path.count
                ? lhs.path.count > rhs.path.count
                : lhs.createdAt < rhs.createdAt
        }
        .map { "\($0.name)=\($0.value)" }
        .joined(separator: "; ")
    }
}
