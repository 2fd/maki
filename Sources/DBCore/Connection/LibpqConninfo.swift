import Foundation

/// `host=… port=… dbname=…`, with the quoting rules of libpq.
enum LibpqConninfo {
    static let keywords: Set<String> = [
        "host", "hostaddr", "port", "dbname", "user", "password", "passfile", "require_auth", "channel_binding", "connect_timeout",
        "client_encoding", "options", "application_name", "fallback_application_name", "keepalives", "keepalives_idle",
        "keepalives_interval", "keepalives_count", "tcp_user_timeout", "replication", "gssencmode", "sslmode", "requiressl",
        "sslnegotiation", "sslcompression", "sslcert", "sslkey", "sslpassword", "sslcertmode", "sslrootcert", "sslcrl", "sslcrldir",
        "sslsni", "ssl_min_protocol_version", "ssl_max_protocol_version", "requirepeer", "krbsrvname", "gsslib", "gssdelegation",
        "service", "target_session_attrs", "load_balance_hosts",
    ]

    /// `nil` when the text is something else. Throws when it is a conninfo string with a mistake.
    /// - Parameter isWhole: it is what a tool got as settings, so it does not need to say a server or a database.
    static func parse(_ text: Scalars, isWhole: Bool = false) throws -> [(key: String, value: String)]? {
        var pairs: [(key: String, value: String)] = []
        var index = text.startIndex
        func skipBlanks() { while index < text.endIndex, text[index].isBlank { index += 1 } }

        while true {
            skipBlanks()
            // The rest is a shell comment or more command line options.
            guard index < text.endIndex, text[index] != "#", text[index] != "-" else { break }
            let key = String(text[index..<keyEnd(in: text, from: index)])
            index += key.unicodeScalars.count
            skipBlanks()
            guard !key.isEmpty, index < text.endIndex, text[index] == "=", !pairs.isEmpty || keywords.contains(key) else {
                if pairs.isEmpty { return nil }
                throw DBError.syntax(message: "Each setting must be written as name=value. Put values with spaces between single quotes.",
                                     position: nil)
            }
            index += 1
            skipBlanks()
            pairs.append((key, isKeywordAssignment(in: text, at: index) ? "" : try value(in: text, at: &index)))
        }
        let locators: Set = ["host", "hostaddr", "dbname"]
        return isWhole && !pairs.isEmpty || pairs.contains { locators.contains($0.key) } ? pairs : nil
    }

    private static func keyEnd(in text: Scalars, from start: Int) -> Int {
        text[start...].firstIndex { !$0.isASCIIAlphanumeric && $0 != "_" } ?? text.endIndex
    }

    /// `password= user=me`: libpq would read `user=me` as the password; an empty value is what people mean.
    private static func isKeywordAssignment(in text: Scalars, at index: Int) -> Bool {
        guard index > text.startIndex, text[index - 1] != "=" else { return false }
        let end = keyEnd(in: text, from: index)
        return end < text.endIndex && text[end] == "=" && keywords.contains(String(text[index..<end]))
    }

    private static func value(in text: Scalars, at index: inout Int) throws -> String {
        let isQuoted = index < text.endIndex && text[index] == "'"
        if isQuoted { index += 1 }
        var result = String.UnicodeScalarView()
        while index < text.endIndex {
            if isQuoted ? text[index] == "'" : text[index].isBlank { break }
            if text[index] == "\\" { index += 1 }
            if index < text.endIndex { result.append(text[index]) }
            index += 1
        }
        if isQuoted {
            guard index < text.endIndex else { throw DBError.syntax(message: "A value has an opening quote but no closing quote.", position: nil) }
            index += 1
        }
        index = min(index, text.endIndex)
        return String(result)
    }
}
