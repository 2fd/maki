import Foundation

/// Cloudflare D1 (D1-1). It has no official connection string, and the ones of the tools put the account, the database and the token in
/// different places, so each part is known by its shape.
enum D1Address {
    private static let apiHost = "api.cloudflare.com", dashboardHost = "dash.cloudflare.com"

    static func isAccount(_ text: String) -> Bool { text.utf8.count == 32 && text.unicodeScalars.allSatisfy { $0.hexDigitValue != nil } }
    static func isDatabase(_ text: String) -> Bool { text.utf8.count == 36 && UUID(uuidString: text) != nil }

    // MARK: Tokens

    /// Only the ones that can be limited to one thing. The others open everything that the user has.
    static func checkToken(_ token: String) throws {
        let isOldGlobalKey = (37...45).contains(token.utf8.count) && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        if token.hasPrefix("cfk_") || isOldGlobalKey { throw globalKey }
        guard !token.hasPrefix("cfoat_") else {
            throw DBError.unsupported("This is the token of a login with the browser, which expires and opens more than D1. Create an API token with only the D1 permission.")
        }
    }

    private static let globalKey = DBError.unsupported("This is a Global API Key of Cloudflare, which opens the whole account. Create an API token with only the D1 permission.")

    /// A token alone.
    static func parseToken(_ text: Scalars) throws -> ParsedConnection? {
        let token = String(text)
        guard token.utf8.count > 20, ["cfut_", "cfat_", "cfk_", "cfoat_"].contains(where: token.hasPrefix) else { return nil }
        return try connection(account: nil, database: nil, token: token)
    }

    // MARK: Addresses

    /// `https://api.cloudflare.com/client/v4/accounts/…/d1/database/…`, and the page of the database in the dashboard. Also the same path in
    /// another host, to refuse it.
    static func isAddress(_ body: Scalars) -> Bool {
        let parts = String(body.prefix { $0 != "?" && $0 != "#" }).split(separator: "/")
        guard let host = parts.first?.lowercased() else { return false }
        let isDatabasePath = parts.contains("d1") && parts.dropFirst().contains { isAccount(String($0)) }
        return isDatabasePath || (host == dashboardHost && parts.contains { isDatabase(String($0)) })
    }

    static func parsePage(_ match: ConnectionStringLocator.URIMatch, in text: PastedText) throws -> ParsedConnection {
        let parts = String(match.bodies[0].prefix { $0 != "?" && $0 != "#" }).split(separator: "/").map(String.init)
        guard let host = parts.first?.lowercased(), host == apiHost || host == dashboardHost else {
            throw DBError.unsupported("This is not an address of Cloudflare. The app only sends a token for D1 to \(apiHost).")
        }
        if text.hasHeader("x-auth-key") { throw globalKey }
        return try connection(account: parts.first(where: isAccount), database: parts.last(where: isDatabase), token: text.bearerToken(for: apiHost) ?? token(in: text.variables))
    }

    /// `d1://account/database?token=…`, `d1://user:token@account/name`, `cloudflare_d1://account:token@database`, `jdbc:d1://database`
    static func parse(_ match: ConnectionStringLocator.URIMatch) throws -> ParsedConnection {
        let uri: URIBody
        do { uri = try URIBody(match.bodies[0]) } catch { throw error.error }
        var parameters = ConnectionParameters(query: uri.query)
        let colon = uri.userinfo?.firstIndex(of: ":")
        let user = uri.userinfo.map { PercentEncoding.decode($0[..<(colon ?? $0.endIndex)]).text }
        let secret = colon.flatMap { colon in uri.userinfo.map { PercentEncoding.decode($0[(colon + 1)...]).text } }
        let path = uri.path.split(separator: "/").map { PercentEncoding.decode($0).text }
        let names = [uri.hosts.first?.host, user].compactMap(\.self) + path + [parameters.take("accountid"), parameters.take("databaseid")].compactMap(\.self)
        return try connection(account: names.first(where: isAccount), database: names.first(where: isDatabase), token: parameters.take("token", "apitoken") ?? secret,
                              name: path.first { !isAccount($0) && !isDatabase($0) })
    }

    // MARK: Variables

    static func readVariables(_ text: PastedText) throws -> ParsedConnection? {
        let variables = text.variables
        let database = variables.value(endingIn: "CLOUDFLARE_DATABASE_ID", "D1_DATABASE_ID", "D1_DB_ID", "CF_DATABASE_ID", "D1_ID")
        let account = variables.value(endingIn: "CLOUDFLARE_ACCOUNT_ID", "CF_ACCOUNT_ID", "D1_ACCOUNT_ID")
        let isForD1 = database != nil || variables.has(endingIn: "D1_TOKEN", "D1_API_TOKEN")
        // The same variables also publish a Worker, next to the address of another database.
        let isAlone = (account != nil || variables.has(endingIn: "CLOUDFLARE_API_KEY", "CLOUDFLARE_API_TOKEN")) && ConnectionStringLocator.locateURIs(in: text.lines).first == nil
        guard isForD1 || isAlone, text.command == nil else { return nil }
        let token = token(in: variables)
        if token == nil, variables.has(endingIn: "CLOUDFLARE_API_KEY", "CF_API_KEY", "CLOUDFLARE_GLOBAL_API_KEY") { throw globalKey }
        return try connection(account: account, database: database, token: token)
    }

    static func token(in variables: PastedVariables) -> String? {
        variables.value(endingIn: "CLOUDFLARE_D1_TOKEN", "CLOUDFLARE_D1_API_TOKEN", "D1_TOKEN", "D1_API_TOKEN", "CLOUDFLARE_API_TOKEN", "CLOUDFLARE_TOKEN", "CF_API_TOKEN")
    }

    // MARK: Connection

    static func connection(account: String?, database: String?, token: String?, name: String? = nil, hints: [String] = [],
                           alternatives: [ConnectionConfig] = []) throws -> ParsedConnection {
        let hasAccount = account.map(isAccount) ?? false, hasDatabase = database.map(isDatabase) ?? false
        var draft = ServiceDraft(.d1(D1Database(accountID: hasAccount ? account ?? "" : "", databaseID: hasDatabase ? database ?? "" : "")))
        if !hasAccount {
            draft.missing.insert(.accountID)
            draft.notes.append(account == nil ? "The text has no account ID. Copy it from the address of the dashboard of Cloudflare."
                : "The account ID is not valid. It has 32 digits and letters from a to f.")
        }
        if !hasDatabase {
            draft.missing.insert(.databaseID)
            draft.notes.append(database == nil && name == nil ? "The text has no database ID. Copy it from the page of the database."
                : "The database ID is not valid. It is not the name: copy the ID from the page of the database.")
        }
        try draft.setToken(token)
        if let token = draft.token { try checkToken(token) } else if draft.missing.insert(.password).inserted {
            draft.notes.append("The text has no token. Create an API token with only the D1 permission, and type it.")
        }
        (draft.name, draft.hints) = (name.flatMap { Placeholder.isWhole($0.scalars) ? nil : $0 }, hints)
        return try draft.finish(alternatives: alternatives)
    }
}
