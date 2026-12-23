public enum PostgresEncoding {
    /// Whether a text in this encoding has its quotes and backslashes where a reader of UTF-8 sees them.
    ///
    /// The others are the ones that the server takes only from clients, like SJIS and GBK. The second byte of their characters can be a
    /// backslash, and the server reads the text after the conversion, so `\'` can be the end of a string. A name that is not known is
    /// one of them.
    /// - Parameter name: As in `client_encoding`, in any of the forms that the server takes.
    public static func keepsQuotes(_ name: String) -> Bool {
        let name = name.lowercased()
        guard name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_ ".contains($0)) }) else { return false }
        return names.contains(where: name.filter { $0.isLetter || $0.isNumber }.hasPrefix)
    }

    /// How they start.
    private static let names = [
        "abc", "alt", "default", "euc", "iso8859", "koi8", "latin", "muleinternal", "sqlascii", "tcvn", "unicode", "utf8", "vscii", "win1", "win8",
        "windows1", "windows8",
    ]
}
