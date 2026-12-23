/// Takes the servers and the users of a connection out of an error for the history and the activity log: they must not stay on the
/// disk (D7).
///
/// Names are only recognised whole. A user is often called like something else, such as its database, so it is hidden only where
/// the message uses it as a user.
public struct ConnectionMask: Sendable {
    enum Subject {
        /// Written by a driver, `ssh` or the login. It may also name servers that the connection does not have, such as the other
        /// members of a replica set or the one behind an alias of `~/.ssh/config`, so everything that looks like a server or like
        /// `user@server` is hidden.
        case connection
        /// What the server says about a statement, which has names of its own.
        case statement
    }

    /// Words before the name of a user in the messages of the servers.
    private static let userWords: Set = ["user", "username", "role", "login", "account"]
    private static let quotes = Set("'\"`“”‘’«»".unicodeScalars)
    /// What `ssh` writes before a server without its port. Without a domain, nothing else tells it from other words.
    private static let serverPhrases = ["resolve hostname ", "known for ", "host key for ", "timeout, server "].map { Array($0.unicodeScalars) }
    /// The names in a certificate, which are the end of the message.
    private static let certificatePhrase = Array("it is for ".unicodeScalars)
    /// Endings of the files that the messages name, which look like the ones of a domain.
    private static let fileEndings: Set = ["conf", "cnf", "pem", "crt", "cer", "key", "p12", "pfx", "log", "sock", "db", "sqlite", "sqlite3"]
    /// The second part of algorithms such as `curve25519-sha256@libssh.org`.
    private static let algorithmOwners: Set = ["openssh.com", "libssh.org"]
    private static let longestMessage = 8_000, longestUser = 256

    /// Longest first: one may be the start of another.
    private let hosts: [(name: [Unicode.Scalar], replacement: String)]
    /// Hidden in every message.
    private let paths: [(name: [Unicode.Scalar], replacement: String)], identifiers: [(name: [Unicode.Scalar], replacement: String)]
    private let users: [[Unicode.Scalar]]
    /// The CLI of AWS writes who is logged in, which the connection does not have.
    private let hidesCloudAccount: Bool
    /// A MongoDB SRV name stands for servers of its domain, with names that only DNS knows.
    private let domain: String?

    public init(_ connection: ConnectionConfig) {
        hosts = Self.sorted(Self.servers(of: connection))
        paths = Self.sorted(Self.paths(of: connection))
        identifiers = Self.sorted(Self.identifiers(of: connection))
        users = Self.users(of: connection).filter { !$0.isEmpty }.map { Array($0.unicodeScalars) }
        hidesCloudAccount = Self.logsInWithAWS(connection)
        let parent = (connection.primaryHost?.host ?? "").lowercased().drop { $0 != "." }
        domain = connection.usesSRV && parent.dropFirst().contains(".") ? String(parent) : nil
    }

    private static func sorted(_ marks: [Mark]) -> [(name: [Unicode.Scalar], replacement: String)] {
        marks.map { (lowercased($0.name.unicodeScalars), $0.replacement) }.filter { !$0.0.isEmpty }.sorted { $0.0.count > $1.0.count }
    }

    /// Lowercase may have another length outside of ASCII, so each character stays by itself.
    private static func lowercased(_ scalars: some Sequence<Unicode.Scalar>) -> [Unicode.Scalar] {
        scalars.map { $0.properties.lowercaseMapping.unicodeScalars.first ?? $0 }
    }

    /// The message of an error, without those names and not longer than what a log needs.
    /// - Parameter isConnecting: nothing was sent yet, so what the server says is about the connection too.
    public func message(of error: DBError, isConnecting: Bool = false) -> String {
        let subject: Subject = switch error {
        case .server where isConnecting: .connection
        // These never name a server, and `db.users` is a collection.
        case .server, .syntax, .unsupported, .conflict, .cancelled, .file: .statement
        case .connection, .authentication, .tls, .tunnel, .timeout, .outcomeUnknown, .protocolViolation: .connection
        }
        return hide(in: String(error.localizedDescription.unicodeScalars.prefix(Self.longestMessage)), subject)
    }

    func hide(in text: String, _ subject: Subject) -> String {
        let scalars = Array(text.unicodeScalars)
        let lowercased = Self.lowercased(scalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let isStart = index == 0 || !Self.isPartOfName(scalars[index - 1])
            if isStart, let (end, replacement) = name(at: index, in: scalars, lowercased, subject) {
                result.append(contentsOf: replacement.unicodeScalars)
                index = end
            } else {
                result.append(scalars[index])
                index += 1
            }
        }
        return String(result)
    }

    private func name(at start: Int, in text: [Unicode.Scalar], _ lowercased: [Unicode.Scalar], _ subject: Subject) -> (end: Int, String)? {
        // What follows a path can be more of it, as in `shop.db-wal`.
        for path in paths where lowercased[start...].starts(with: path.name) { return (start + path.name.count, path.replacement) }
        for identifier in identifiers {
            // `project.dataset.table` names it too.
            if let end = Self.end(of: identifier.name, at: start, in: lowercased, canHavePoint: true) { return (end, identifier.replacement) }
        }
        if hidesCloudAccount, let found = Self.cloudAccount(at: start, in: lowercased, subject) { return found }
        for user in users {
            guard let end = Self.end(of: user, at: start, in: text), let userEnd = Self.endOfUser(from: start, to: end, in: text, lowercased, subject) else { continue }
            return (userEnd, Self.user)
        }
        guard subject == .connection else { return nil }
        if Self.isAfter(Self.certificatePhrase, start, in: lowercased) { return (text.last == "." ? text.count - 1 : text.count, Self.server) }
        if let end = Self.endOfUnknownUser(at: start, in: text, lowercased) { return (end, Self.user) }

        // `[::1]:5432`
        let isBracketed = text[start] == "["
        for host in hosts {
            guard let end = Self.end(of: host.name, at: isBracketed ? start + 1 : start, in: lowercased) else { continue }
            guard isBracketed else { return (Self.endOfPort(at: end, in: text) ?? end, host.replacement) }
            if end < text.count, text[end] == "]" { return (Self.endOfPort(at: end + 1, in: text) ?? end + 1, host.replacement) }
        }
        if let end = Self.endOfIPv6(at: isBracketed ? start + 1 : start, in: lowercased) {
            let closed = isBracketed && end < text.count && text[end] == "]" ? end + 1 : end
            return (Self.endOfPort(at: closed, in: text) ?? closed, Self.server)
        }

        var end = start
        while end < text.count, Self.isPartOfName(text[end]) { end += 1 }
        // The end of a sentence.
        while end > start, text[end - 1] == "." { end -= 1 }
        guard end > start else { return nil }
        let word = String(String.UnicodeScalarView(lowercased[start..<end]))
        let portEnd = Self.endOfPort(at: end, in: text)
        let numbers = word.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        let isAddress = numbers.count == 4 && !numbers.contains(nil)
        let isServer = isAddress || domain.map(word.hasSuffix) == true || (portEnd != nil && word.contains { $0.isLetter }) || (start > 0 && text[start - 1] == "@" && !Self.algorithmOwners.contains(word))
            || Self.serverPhrases.contains { Self.isAfter($0, start, in: lowercased) } || (Self.isDomain(word) && (start == 0 || text[start - 1] != "/"))
        return isServer ? (portEnd ?? end, Self.server) : nil
    }

    // MARK: Parts

    private static func isAfter(_ phrase: [Unicode.Scalar], _ start: Int, in lowercased: [Unicode.Scalar]) -> Bool {
        start >= phrase.count && lowercased[(start - phrase.count)..<start].elementsEqual(phrase)
    }

    /// `db.example.com`, but not `16.2`, `pg_hba.conf` nor `e.g`.
    private static func isDomain(_ word: String) -> Bool {
        let labels = word.split(separator: ".")
        guard labels.count > 1, let last = labels.last, !fileEndings.contains(String(last)), !algorithmOwners.contains(word) else { return false }
        return last.hasPrefix("xn--") || (last.count > 1 && last.allSatisfy(\.isLetter))
    }

    /// `fe80::1%en0`, but not a time such as `10:20:30`.
    private static func endOfIPv6(at start: Int, in lowercased: [Unicode.Scalar]) -> Int? {
        let address = lowercased[start...].prefix(46).prefix { ("0"..."9").contains($0) || ("a"..."f").contains($0) || $0 == ":" || $0 == "." }
        let colons = address.count { $0 == ":" }
        guard colons == 7 || zip(address, address.dropFirst()).contains(where: { $0 == ":" && $1 == ":" }) else { return nil }
        guard address.endIndex < lowercased.count, lowercased[address.endIndex] == "%" else { return address.last == "." || (address.last == ":" && colons == 7) ? address.endIndex - 1 : address.endIndex }
        return lowercased[(address.endIndex + 1)...].firstIndex { !isPartOfName($0) } ?? lowercased.count
    }

    /// The end of `deploy` in `deploy@server`, for a user that the connection does not have.
    private static func endOfUnknownUser(at start: Int, in text: [Unicode.Scalar], _ lowercased: [Unicode.Scalar]) -> Int? {
        var end = start
        while end < min(text.count, start + longestUser), isPartOfName(text[end]) || "\\+~%$".unicodeScalars.contains(text[end]) { end += 1 }
        guard end > start, end + 1 < text.count, text[end] == "@", isPartOfName(text[end + 1]) || text[end + 1] == "[" else { return nil }
        let server = String(String.UnicodeScalarView(lowercased[(end + 1)...].prefix(16)))
        return algorithmOwners.contains { server.hasPrefix($0) } ? nil : end
    }

    static func isPartOfName(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "-_.".unicodeScalars.contains(scalar)
    }

    /// Where `name` ends, if it is at `start` and it is not the start of a longer name.
    /// - Parameter canHavePoint: What comes after a point is another name, and not more of this one.
    private static func end(of name: [Unicode.Scalar], at start: Int, in text: [Unicode.Scalar], canHavePoint: Bool = false) -> Int? {
        let end = start + name.count
        guard end <= text.count, text[start..<end].elementsEqual(name) else { return nil }
        guard end < text.count, isPartOfName(text[end]) else { return end }
        let isEndOfSentence = text[end] == "." && (end + 1 == text.count || !isPartOfName(text[end + 1]))
        return isEndOfSentence || (canHavePoint && text[end] == ".") ? end : nil
    }

    /// `:5432`, or ` port 22` as `ssh` writes it.
    private static func endOfPort(at start: Int, in text: [Unicode.Scalar]) -> Int? {
        var digits = start
        if text[start...].starts(with: " port ".unicodeScalars) { digits += 6 } else if start < text.count, text[start] == ":" { digits += 1 } else { return nil }
        let end = text[digits...].firstIndex { !("0"..."9").contains($0) } ?? text.count
        return (1...5).contains(end - digits) ? end : nil
    }

    /// Where the mention of a user ends, or `nil` if the name is something else there.
    private static func endOfUser(from start: Int, to end: Int, in text: [Unicode.Scalar], _ lowercased: [Unicode.Scalar], _ subject: Subject) -> Int? {
        let isQuoted = start > 0 && quotes.contains(text[start - 1]) && end < text.count && quotes.contains(text[end])
        // `'ada'@'10.0.0.5'` of MySQL: the second part is this Mac as the server sees it.
        if isQuoted, end + 2 < text.count, text[end + 1] == "@", quotes.contains(text[end + 2]) {
            return text[(end + 3)...].firstIndex(where: quotes.contains) ?? text.count
        }
        if end < text.count, text[end] == "@" { return end }
        if isQuoted, subject == .connection { return end }

        // The word before it, without the quote and the space in between.
        var wordEnd = isQuoted ? start - 1 : start
        while wordEnd > 0, " :=".unicodeScalars.contains(text[wordEnd - 1]) { wordEnd -= 1 }
        var wordStart = wordEnd
        while wordStart > 0, isPartOfName(text[wordStart - 1]) { wordStart -= 1 }
        return userWords.contains(String(String.UnicodeScalarView(lowercased[wordStart..<wordEnd]))) ? end : nil
    }
}
