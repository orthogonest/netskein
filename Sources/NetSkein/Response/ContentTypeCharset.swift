import Foundation

/// Reads the `charset` parameter of a `Content-Type` value (RFC 9110 section 8.3.2).
enum ContentTypeCharset {
    /// The charsets NetSkein can decode, by lowercase name. Foundation has no lookup by IANA name
    /// that works on every platform, so the common ones are listed here.
    private static let encodings: [String: String.Encoding] = [
        "utf-8": .utf8,
        "utf8": .utf8,
        "us-ascii": .ascii,
        "ascii": .ascii,
        "iso-8859-1": .isoLatin1,
        "latin1": .isoLatin1,
        "iso-8859-2": .isoLatin2,
        "windows-1250": .windowsCP1250,
        "windows-1251": .windowsCP1251,
        "windows-1252": .windowsCP1252,
        "utf-16": .utf16,
        "utf-16le": .utf16LittleEndian,
        "utf-16be": .utf16BigEndian,
        "shift_jis": .shiftJIS,
        "euc-jp": .japaneseEUC,
        "iso-2022-jp": .iso2022JP,
    ]

    /// The encoding that `contentType` names with `charset`, or `nil` when it names none or one
    /// that isn't listed.
    ///
    /// ```
    /// text/html; charset="ISO-8859-1"  ->  .isoLatin1
    /// ```
    static func encoding(in contentType: String?) -> String.Encoding? {
        guard let contentType else { return nil }

        for parameter in contentType.split(separator: ";").dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard
                pair.count == 2,
                pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset"
            else { continue }

            // The value is a token or a quoted string, and charset names ignore case
            let name = pair[1].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                .lowercased()
            return encodings[name]
        }
        return nil
    }
}
