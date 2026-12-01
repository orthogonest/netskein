import Foundation

/// A cookie that a server set with `Set-Cookie`, stored the way RFC 6265 describes.
///
/// NetSkein parses each `Set-Cookie` header into a `Cookie`, checks it, and hands it to your
/// ``CookieJar``. The attributes say where and when the cookie is sent back:
///
/// - ``domain`` and ``isHostOnly``: which hosts get it.
/// - ``path``: which paths on those hosts get it.
/// - ``isSecure``: whether it is sent only over `https`.
/// - ``expiresAt``: when it stops being sent.
///
/// Call ``matches(_:at:)`` to check all of them at once for a request URL.
///
/// ## Topics
///
/// ### Creating a Cookie
///
/// - ``init(name:value:domain:isHostOnly:path:expiresAt:isSecure:isHTTPOnly:createdAt:)``
///
/// ### Matching a Request
///
/// - ``matches(_:at:)``
/// - ``isExpired(at:)``
///
/// ### Identifying a Cookie
///
/// - ``id-swift.property``
/// - ``ID-swift.struct``
public struct Cookie: Sendable, Hashable {
    /// The cookie's name.
    public var name: String

    /// The cookie's value, exactly as the server sent it, without decoding.
    ///
    /// It's sent as given, in a `Cookie` header that separates cookies with `;`. A cookie you
    /// create with a `;` in its value is read by the server as two cookies, so add a separate
    /// ``Cookie`` for each instead.
    public var value: String

    /// The host the cookie belongs to, in lowercase and without a leading dot, such as
    /// `example.com`.
    public var domain: String

    /// Whether the cookie is sent only to ``domain`` itself, not to its subdomains.
    ///
    /// It's `true` when the server sent no `Domain` attribute.
    public var isHostOnly: Bool

    /// The path the cookie is sent to, together with the paths under it, such as `/api`.
    public var path: String

    /// When the cookie expires, or `nil` for a cookie that lasts until the jar is cleared.
    ///
    /// Set from `Max-Age` when the server sent it, otherwise from `Expires`.
    public var expiresAt: Date?

    /// Whether the cookie is sent only over a secure scheme, `https` or `wss`.
    public var isSecure: Bool

    /// Whether the server marked the cookie `HttpOnly`. NetSkein sends it like any other.
    public var isHTTPOnly: Bool

    /// When the cookie was first stored. Cookies with the same path are sent oldest first.
    public var createdAt: Date

    /// Creates a cookie, for example to send one the server never set.
    ///
    /// - Parameters:
    ///   - name: The cookie's name.
    ///   - value: The cookie's value. It's sent as given, so don't put a `;` in it: the server
    ///     would read it as another cookie.
    ///   - domain: The host the cookie belongs to, such as `example.com`. It's lowercased, and a
    ///     leading dot is removed.
    ///   - isHostOnly: Whether only `domain` itself gets the cookie, not its subdomains
    ///     (default: `true`).
    ///   - path: The path the cookie is sent to, with the paths under it (default: `/`).
    ///   - expiresAt: When the cookie expires (default: `nil`). `nil` keeps it until the jar is
    ///     cleared.
    ///   - isSecure: Whether the cookie is sent only over `https` or `wss` (default: `false`).
    ///   - isHTTPOnly: Whether the cookie is marked `HttpOnly` (default: `false`).
    ///   - createdAt: When the cookie was first stored (default: now).
    public init(
        name: String,
        value: String,
        domain: String,
        isHostOnly: Bool = true,
        path: String = "/",
        expiresAt: Date? = nil,
        isSecure: Bool = false,
        isHTTPOnly: Bool = false,
        createdAt: Date = .now
    ) {
        self.name = name
        self.value = value
        self.domain = Self.canonicalDomain(domain)
        self.isHostOnly = isHostOnly
        self.path = path
        self.expiresAt = expiresAt
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
        self.createdAt = createdAt
    }
}

// MARK: - Identity

extension Cookie: Identifiable {
    /// What makes two cookies the same cookie: their name, domain and path.
    ///
    /// A new cookie with the same ID replaces the stored one, and an expired one deletes it.
    public struct ID: Sendable, Hashable {
        /// The cookie's name.
        public var name: String

        /// The cookie's domain.
        public var domain: String

        /// The cookie's path.
        public var path: String
    }

    /// The cookie's name, domain and path, which identify it in a jar.
    public var id: ID {
        ID(name: name, domain: domain, path: path)
    }
}

// MARK: - Matching

extension Cookie {
    /// Returns whether the cookie has expired at `now`.
    ///
    /// - Parameter now: The time to check against (default: now).
    /// - Returns: `true` when ``expiresAt`` is at or before `now`.
    public func isExpired(at now: Date = .now) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    /// Returns whether the cookie should be sent on a request to `url`, following RFC 6265
    /// section 5.4.
    ///
    /// The cookie matches when all of these are true:
    ///
    /// - The URL's host is ``domain``, or, unless ``isHostOnly``, a subdomain of it.
    /// - The URL's path is ``path`` or a path under it.
    /// - The URL's scheme is `https` or `wss`, if the cookie ``isSecure``.
    /// - The cookie hasn't expired at `now`.
    ///
    /// - Parameters:
    ///   - url: The URL the request goes to.
    ///   - now: The time to check expiry against (default: now).
    /// - Returns: `true` when the cookie should be sent with the request.
    public func matches(_ url: URL, at now: Date = .now) -> Bool {
        guard let host = url.host?.lowercased() else { return false }

        let hostMatches = isHostOnly ? host == domain : Self.domain(host, matches: domain)
        guard hostMatches, Self.path(Self.requestPath(of: url), matches: path) else {
            return false
        }

        if isSecure, !["https", "wss"].contains(url.scheme?.lowercased() ?? "") {
            return false
        }
        return !isExpired(at: now)
    }
}

// MARK: - RFC 6265 Helpers

extension Cookie {
    /// `domain` in lowercase, without a leading dot.
    static func canonicalDomain(_ domain: String) -> String {
        let lowercased = domain.lowercased()
        return lowercased.hasPrefix(".") ? String(lowercased.dropFirst()) : lowercased
    }

    /// RFC 6265 section 5.1.3: `host` is `domain`, or a subdomain of it when `host` isn't an
    /// IP address.
    static func domain(_ host: String, matches domain: String) -> Bool {
        if host == domain { return true }
        return host.hasSuffix("." + domain) && !isIPAddress(host)
    }

    /// RFC 6265 section 5.1.4: `requestPath` is `cookiePath`, or a path under it.
    static func path(_ requestPath: String, matches cookiePath: String) -> Bool {
        if requestPath == cookiePath { return true }
        guard requestPath.hasPrefix(cookiePath) else { return false }
        if cookiePath.hasSuffix("/") { return true }
        return requestPath.dropFirst(cookiePath.count).first == "/"
    }

    /// RFC 6265 section 5.1.4: the directory of the request's path, used when a cookie sets
    /// no `Path`.
    static func defaultPath(of url: URL) -> String {
        let path = requestPath(of: url)
        guard let lastSlash = path.lastIndex(of: "/"), lastSlash != path.startIndex else {
            return "/"
        }
        return String(path[..<lastSlash])
    }

    /// The URL's path still percent-encoded, or `/` when it has none.
    static func requestPath(of url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        guard let path, path.hasPrefix("/") else { return "/" }
        return path
    }

    /// Whether `host` is an IPv4 or IPv6 address rather than a name.
    private static func isIPAddress(_ host: String) -> Bool {
        host.contains(":") || host.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }
}
