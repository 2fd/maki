import Foundation

/// The token of one server of libSQL in a text that can have several. A token opens its database for whoever has it, so it only goes to the
/// server that the text gives it to: when that is not clear, the user types it (TUR-1).
struct LibSQLToken {
    var value: String?
    /// The text has a token, and nothing says that it is for this server.
    var isUnclear = false

    static let cloudDomain = ".turso.io"
    /// In `DATABASE_URL` only an address of libSQL counts.
    static let addressNames = ["TURSO_DATABASE_URL", "TURSO_URL", "TURSO_DB_URL", "TURSO_CONNECTION_URL", "LIBSQL_URL", "LIBSQL_DATABASE_URL", "LIBSQL_DB_URL",
                               "ASTRO_DB_REMOTE_URL"]
    private static let tokenNames = ["TURSO_AUTH_TOKEN", "TURSO_DB_AUTH_TOKEN", "TURSO_DATABASE_AUTH_TOKEN", "TURSO_DATABASE_TOKEN", "LIBSQL_AUTH_TOKEN",
                                     "LIBSQL_DB_AUTH_TOKEN", "DATABASE_AUTH_TOKEN", "DB_AUTH_TOKEN", "ASTRO_DB_APP_TOKEN"]

    /// - Parameters:
    ///   - server: as `ConnectionStringLocator.server` gives it.
    ///   - variable: the one that has the address.
    static func find(for server: String, in variable: String?, of text: PastedText) -> LibSQLToken {
        if let token = text.bearerToken(for: server) ?? token(for: server, in: variable, of: text) ?? text.quotedToken(for: server) { return LibSQLToken(value: token) }
        return LibSQLToken(isUnclear: text.hasToken || ([text.variables] + text.elsewhere).contains { $0.name(endingIn: tokenNames) != nil })
    }

    /// For a text without an address. The user types it, and has to know of which database the token is.
    static func only(in text: PastedText) -> LibSQLToken {
        let tokens = Set(tokenVariables(of: text).compactMap { text.variables[$0.name] })
        return tokens.count == 1 ? LibSQLToken(value: tokens.first) : LibSQLToken(isUnclear: !tokens.isEmpty)
    }

    // MARK: Databases

    /// What the variables of one database have in common: `STORAGE_TURSO` in `STORAGE_TURSO_DATABASE_URL` and `STORAGE_TURSO_AUTH_TOKEN`.
    private struct Group: Equatable {
        let start: String
        /// Without the product, which people mix: `STORAGE`.
        let owner: String

        init(_ name: String, endings: [String]) {
            func dropping(_ endings: [String], _ text: String) -> String? {
                endings.first { text == $0 || text.hasSuffix("_" + $0) }.map { String(text.dropLast($0.count + 1)) }
            }
            start = dropping(endings, name) ?? name
            owner = dropping(["ASTRO_DB", "TURSO", "LIBSQL"], start) ?? start
        }

        init(address name: String) { self.init(name, endings: ["DATABASE_URL", "CONNECTION_URL", "REMOTE_URL", "DB_URL", "URL"]) }
        init(token name: String) { self.init(name, endings: ["DATABASE_AUTH_TOKEN", "DATABASE_TOKEN", "DB_AUTH_TOKEN", "AUTH_TOKEN", "APP_TOKEN"]) }
    }

    private struct Database {
        let server: String
        /// `nil` when it is not in a variable.
        let group: Group?
    }

    static func hasSeveral(_ text: PastedText) -> Bool { Set(databases(of: text).map(\.server)).count > 1 }

    private static func databases(of text: PastedText) -> [Database] {
        let variables = text.variables
        var databases = variables.names.compactMap { name -> Database? in
            guard let address = variables[name].flatMap({ ConnectionStringLocator.servers(in: $0.scalars).first }) else { return nil }
            let isNamed = addressNames.contains { name == $0 || name.hasSuffix("_" + $0) }
            return isNamed || isLibSQL(address) ? Database(server: address.server, group: Group(address: name)) : nil
        }
        for line in text.lines where line.first != "#" {
            for address in ConnectionStringLocator.servers(in: line) where isLibSQL(address) && !databases.contains(where: { $0.server == address.server }) {
                databases.append(Database(server: address.server, group: nil))
            }
        }
        return databases
    }

    private static func isLibSQL(_ address: (scheme: String, body: Scalars, server: String)) -> Bool {
        switch ConnectionScheme(address.scheme)?.service {
        case .libSQL: true
        case .web: LibSQLAddress.isAddress(address.server.scalars) || LibSQLAddress.isAddress(address.body)
        default: false
        }
    }

    /// Turso gives tokens for all the databases of a group, and all of them are the same server.
    private static func isCloud(_ server: String) -> Bool { server.prefix { $0 != ":" }.hasSuffix(cloudDomain) }

    // MARK: Variables

    private static func tokenVariables(of text: PastedText) -> [(name: String, group: Group)] {
        tokenNames.flatMap { ending in text.variables.names.filter { $0 == ending || $0.hasSuffix("_" + ending) } }
            .filter { text.variables[$0] != nil }.map { ($0, Group(token: $0)) }
    }

    /// From the variable that is closest to the one of the address. What another server could also claim is of nobody.
    private static func token(for server: String, in variable: String?, of text: PastedText) -> String? {
        let tokens = tokenVariables(of: text).filter { token in variable.map { text.variables.isSet(token.name, for: $0) } ?? true }
        guard !tokens.isEmpty else { return nil }
        let others = databases(of: text).filter { $0.server != server }
        let isOneServer = isCloud(server) && others.allSatisfy { isCloud($0.server) }
        let group = variable.map { Group(address: $0) }

        func first(_ isClose: (Group) -> Bool, unless isClaimed: (Database) -> Bool) -> String? {
            guard isOneServer || !others.contains(where: isClaimed) else { return nil }
            return tokens.first { isClose($0.group) }.flatMap { text.variables[$0.name] }
        }
        if let group {
            if let token = first({ $0 == group }, unless: { $0.group == group })
                ?? first({ $0.owner == group.owner }, unless: { $0.group.map { $0.owner == group.owner } ?? true }) { return token }
        }
        return first({ $0.owner.isEmpty }, unless: { _ in true })
    }
}
