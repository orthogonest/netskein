import Foundation
import NIOConcurrencyHelpers

/// A ``CookieJar`` that keeps cookies in memory.
///
/// Cookies last until they expire, until you call ``clear()``, or until the jar is released.
/// The jar is safe to share between clients and tasks.
///
/// ```swift
/// let jar = MemoryCookieJar()
/// let client = NetSkeinClient.builder()
///     .cookieJar(jar)
///     .build()
/// ```
///
/// ## Topics
///
/// ### Creating a Jar
///
/// - ``init()``
///
/// ### Adding and Removing Cookies
///
/// - ``set(_:)``
/// - ``clear()``
///
/// ### Storing and Sending Cookies
///
/// - ``store(_:from:)``
/// - ``cookies(for:)``
public final class MemoryCookieJar {
    private let storage: NIOLockedValueBox<[Cookie.ID: Cookie]>

    /// Creates an empty jar.
    public init() {
        storage = NIOLockedValueBox([:])
    }
}

extension MemoryCookieJar: CookieJar {
    /// Stores `cookie`, replacing the one with the same ``Cookie/id-swift.property``, or removes
    /// that one when `cookie` has expired.
    ///
    /// Use it to send a cookie the server never set, such as a session token you got elsewhere.
    /// A replaced cookie keeps its ``Cookie/createdAt``. The cookie's value is sent as given, so
    /// it must not contain a `;`: see ``Cookie/value``.
    ///
    /// - Parameter cookie: The cookie to store.
    public func set(_ cookie: Cookie) {
        let now = Date.now
        storage.withLockedValue { cookies in
            guard !cookie.isExpired(at: now) else {
                cookies[cookie.id] = nil
                return
            }
            var stored = cookie
            if let existing = cookies[cookie.id] {
                stored.createdAt = existing.createdAt
            }
            cookies[cookie.id] = stored
        }
    }

    /// Removes every cookie from the jar.
    public func clear() {
        storage.withLockedValue { $0.removeAll() }
    }

    /// Stores each of `cookies` with ``set(_:)``.
    ///
    /// - Parameters:
    ///   - cookies: The cookies a response set.
    ///   - url: The URL of the request the response answered. Not used.
    public func store(_ cookies: [Cookie], from url: URL) {
        for cookie in cookies {
            set(cookie)
        }
    }

    /// Returns the cookies that match `url`, and removes the ones that have expired.
    ///
    /// - Parameter url: The URL the request goes to.
    /// - Returns: The cookies to send, in no particular order.
    public func cookies(for url: URL) -> [Cookie] {
        let now = Date.now
        return storage.withLockedValue { cookies in
            cookies = cookies.filter { !$0.value.isExpired(at: now) }
            return cookies.values.filter { $0.matches(url, at: now) }
        }
    }
}
