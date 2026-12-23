import Foundation

/// What a connection has that must not stay on the disk (D7), besides its servers and its users.
extension ConnectionMask {
    typealias Mark = (name: String, replacement: String)

    static let server = "<server>", sshServer = "<SSH server>", user = "<user>", file = "<file>", folder = "<folder>"
    private static let account = "<account>", databaseID = "<database>", project = "<project>", profile = "<profile>"

    /// Servers, and other names that can also be the one of a table or a column. They are only hidden in what is about the connection.
    static func servers(of connection: ConnectionConfig) -> [Mark] {
        var names: [Mark] = connection.hosts.map { ($0.host, server) }
        if let ssh = connection.ssh { names.append((ssh.host, sshServer)) }
        if case .file(let file)? = connection.service { names.append((file.name, Self.file)) }
        for case .awsIAM(let identity) in logins(of: connection) { names.append((identity.profile ?? "", profile)) }
        return names
    }

    /// The folder too: it often has the name of the user of this Mac.
    static func paths(of connection: ConnectionConfig) -> [Mark] {
        guard case .file(let file)? = connection.service else { return [] }
        let folder = file.path.lastIndex(of: "/").map { String(file.path[..<$0]) } ?? "", home = NSHomeDirectory()
        return [(file.path, Self.file), (folder, Self.folder)].flatMap { path, mark in
            let short = path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : ""
            // The disk and the message can write the same accents in two ways. For Swift they are equal, so a set would lose one.
            return [path, short].flatMap { [$0, $0.precomposedStringWithCanonicalMapping, $0.decomposedStringWithCanonicalMapping] }.map { ($0, mark) }
        }
    }

    /// Names that a service gives, which nothing else has.
    static func identifiers(of connection: ConnectionConfig) -> [Mark] {
        var names: [Mark] = switch connection.service {
        case .d1(let database): [(database.accountID, account), (database.databaseID, databaseID)]
        case .bigQuery(let place): [(place.project, project), (place.billingProject ?? "", project)]
        case .file, .libSQL, nil: []
        }
        for login in logins(of: connection) {
            switch login {
            case .awsIAM: break
            case .googleIAM(let identity): names.append((identity.account ?? "", user))
            case .google(let credentials):
                names += [(credentials.impersonatedAccount ?? "", user), (credentials.quotaProject ?? "", project)]
                if case .serviceAccount(let key) = credentials.source { names += [(key.email, user), (key.keyID, account)] }
            }
        }
        return names
    }

    static func users(of connection: ConnectionConfig) -> [String] {
        [connection.username, connection.ssh?.username, connection.agentCredentials?.username].compactMap(\.self)
    }

    static func logsInWithAWS(_ connection: ConnectionConfig) -> Bool { logins(of: connection).contains { if case .awsIAM = $0 { true } else { false } } }

    /// `arn:aws:iam::123456789012:user/ada`, from the account on; the address where a company logs in; and the number of the account by itself, which in
    /// what is about a statement can be anything.
    static func cloudAccount(at start: Int, in lowercased: [Unicode.Scalar], _ subject: Subject) -> (end: Int, String)? {
        if lowercased[start...].starts(with: "arn:".unicodeScalars) {
            let rest = lowercased[start...].prefix { !$0.properties.isWhitespace && !"'\"`“”‘’«»,;()[]{}<>".unicodeScalars.contains($0) }
            guard let colon = rest.indices.filter({ rest[$0] == ":" }).dropFirst(3).first else { return nil }
            var end = rest.endIndex
            while end > colon + 1, ".:".unicodeScalars.contains(lowercased[end - 1]) { end -= 1 }
            return (end, String(String.UnicodeScalarView(lowercased[start...colon])) + account)
        }
        var end = lowercased[start...].firstIndex { !isPartOfName($0) } ?? lowercased.count
        while end > start, lowercased[end - 1] == "." { end -= 1 }
        let word = String(String.UnicodeScalarView(lowercased[start..<end]))
        let isAddress = word.hasSuffix(".awsapps.com") || word.hasSuffix(".signin.aws"), isNumber = subject == .connection && word.utf8.count == 12 && word.utf8.allSatisfy { (48...57).contains($0) }
        return isAddress || isNumber ? (end, account) : nil
    }

    private static func logins(of connection: ConnectionConfig) -> [Authentication] {
        [connection.authentication, connection.agentCredentials?.authentication].compactMap(\.self)
    }
}
