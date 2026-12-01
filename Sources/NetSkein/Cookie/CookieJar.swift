import Foundation

/// Stores the cookies a client receives, and picks the ones to send on each request.
///
/// Give a jar to ``NetSkeinClientBuilder/cookieJar(_:)``. NetSkein then does the parts of
/// RFC 6265 that don't depend on how cookies are stored:
///
/// - It parses each `Set-Cookie` header, fills in the default domain and path, and drops a
///   cookie whose `Domain` the response's host doesn't belong to. Then it calls
///   ``store(_:from:)``.
/// - Before each request, it calls ``cookies(for:)``, sorts the cookies (longer paths first,
///   then older first), and sends them in a `Cookie` header.
///
/// ``MemoryCookieJar`` keeps cookies in memory. Conform your own type to keep them somewhere
/// else, such as on disk or in the Keychain.
///
/// NetSkein doesn't check the domain against a public suffix list, so a response from
/// `shop.example.co.uk` can set a cookie for `co.uk`. A jar that needs to refuse those can do it
/// in ``store(_:from:)``.
///
/// ## Topics
///
/// ### Storing and Sending Cookies
///
/// - ``store(_:from:)``
/// - ``cookies(for:)``
public protocol CookieJar: Sendable {
    /// Returns the cookies to send on a request to `url`.
    ///
    /// Return the cookies for which ``Cookie/matches(_:at:)`` is `true`. Order doesn't matter:
    /// NetSkein sorts them.
    ///
    /// - Parameter url: The URL the request goes to.
    /// - Returns: The cookies to send, or an empty array to send none.
    func cookies(for url: URL) async -> [Cookie]

    /// Stores the cookies a response set.
    ///
    /// The cookies have already been checked, and their domain and path filled in. For each one:
    ///
    /// - If it has expired, remove the stored cookie with the same ``Cookie/id-swift.property``.
    ///   This is how servers delete cookies, for example on logout.
    /// - Otherwise, store it, replacing the cookie with the same ``Cookie/id-swift.property``.
    ///   Keep the replaced cookie's ``Cookie/createdAt``.
    ///
    /// - Parameters:
    ///   - cookies: The cookies the response set, in the order the server sent them.
    ///   - url: The URL of the request the response answered.
    func store(_ cookies: [Cookie], from url: URL) async
}
