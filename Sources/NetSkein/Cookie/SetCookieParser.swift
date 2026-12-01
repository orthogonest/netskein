import Foundation

/// Turns a `Set-Cookie` header into a ``Cookie``, following RFC 6265 sections 5.2 and 5.3.
enum SetCookieParser {
    /// Parses `header`, received in a response to `url`.
    ///
    /// - Parameters:
    ///   - header: One `Set-Cookie` header value.
    ///   - url: The URL of the request the response answered.
    ///   - now: The time `Max-Age` counts from, and the cookie's creation time.
    /// - Returns: The cookie, or `nil` when the header is malformed, `url` has no host, or the
    ///   `Domain` attribute names a domain the host doesn't belong to.
    static func parse(_ header: String, from url: URL, at now: Date) -> Cookie? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }

        let parts = header.split(separator: ";", omittingEmptySubsequences: false)
        guard let nameValue = parts.first, let equals = nameValue.firstIndex(of: "=") else {
            return nil
        }
        let name = trimmed(nameValue[..<equals])
        let value = trimmed(nameValue[nameValue.index(after: equals)...])
        guard !name.isEmpty else { return nil }

        var attributes = Attributes()
        for attribute in parts.dropFirst() {
            attributes.read(attribute, now: now)
        }

        // RFC 6265 section 5.3 step 6: a Domain attribute widens the cookie to subdomains, but
        // only to a domain the request's host belongs to
        let domain: String
        let isHostOnly: Bool
        if let attributeDomain = attributes.domain {
            guard Cookie.domain(host, matches: attributeDomain) else { return nil }
            domain = attributeDomain
            isHostOnly = false
        } else {
            domain = host
            isHostOnly = true
        }

        return Cookie(
            name: name,
            value: value,
            domain: domain,
            isHostOnly: isHostOnly,
            path: attributes.path ?? Cookie.defaultPath(of: url),
            expiresAt: attributes.maxAge ?? attributes.expires,
            isSecure: attributes.isSecure,
            isHTTPOnly: attributes.isHTTPOnly,
            createdAt: now
        )
    }

    /// `text` without leading and trailing spaces and tabs.
    static func trimmed(_ text: Substring) -> String {
        let isWhitespace: (Character) -> Bool = { $0 == " " || $0 == "\t" }
        guard let start = text.firstIndex(where: { !isWhitespace($0) }),
            let end = text.lastIndex(where: { !isWhitespace($0) })
        else { return "" }
        return String(text[start...end])
    }
}

// MARK: - Attributes

extension SetCookieParser {
    /// The attributes of one `Set-Cookie` header. When one appears twice, the last one wins.
    struct Attributes {
        var expires: Date?
        var maxAge: Date?
        var domain: String?
        var path: String?
        var isSecure = false
        var isHTTPOnly = false

        /// Reads one `name=value` or `name` attribute, following RFC 6265 section 5.2.
        mutating func read(_ attribute: Substring, now: Date) {
            let name: String
            let value: String
            if let equals = attribute.firstIndex(of: "=") {
                name = trimmed(attribute[..<equals])
                value = trimmed(attribute[attribute.index(after: equals)...])
            } else {
                name = trimmed(attribute)
                value = ""
            }

            switch name.lowercased() {
            case "expires":
                if let date = CookieDate.parse(value) { expires = date }
            case "max-age":
                if let date = Self.maxAge(value, now: now) { maxAge = date }
            case "domain":
                if !value.isEmpty { domain = Cookie.canonicalDomain(value) }
            case "path":
                path = value.hasPrefix("/") ? value : nil
            case "secure":
                isSecure = true
            case "httponly":
                isHTTPOnly = true
            default:
                // Attributes NetSkein doesn't act on, such as SameSite, are ignored
                break
            }
        }

        /// RFC 6265 section 5.2.2: a number of seconds from now. Zero or less means the cookie
        /// has already expired.
        static func maxAge(_ value: String, now: Date) -> Date? {
            let digits = value.hasPrefix("-") ? value.dropFirst() : Substring(value)
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            guard let seconds = Int(value) else {
                // Too many digits for an Int: as far in the past or the future as it gets
                return value.hasPrefix("-") ? .distantPast : .distantFuture
            }
            return seconds <= 0 ? .distantPast : now.addingTimeInterval(TimeInterval(seconds))
        }
    }
}
