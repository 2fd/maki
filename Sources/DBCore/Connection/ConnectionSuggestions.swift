import Foundation

/// Guesses for the form, from the host and the database name. Never from credentials.
enum ConnectionSuggestions {
    static func environment(host: HostPort, database: String?) -> (environment: ConnectionEnvironment, note: String?) {
        // `.dev` is a public suffix: `db.shop.dev` says nothing about the environment.
        let name = host.host.lowercased().hasSuffix(".dev") ? String(host.host.dropLast(4)) : host.host
        let hint = hinted(in: [name, database ?? ""])
        if host.isLoopback {
            return (.local, hint == .production ? "The host is this Mac, but the name suggests production. Check the environment." : nil)
        }
        if let hint { return (hint, nil) }
        return (.development, "Nothing in the host or database name tells the environment. It is set to Development.")
    }

    static func name(engine: Engine, host: HostPort, database: String?, environment: ConnectionEnvironment) -> String {
        let base: String
        if let database, engine != .redis, !genericDatabases.contains(database.lowercased()) {
            base = String(database.prefix(60))
        } else if host.isLoopback {
            return "Local \(engine.displayName)"
        } else if !isAddress(host.host), let label = host.host.split(separator: ".").first {
            base = String(label)
        } else {
            base = engine.displayName
        }
        // Otherwise the staging and production copies of a database would get the same name.
        guard environment == .production || environment == .staging, hinted(in: [base]) == nil else { return base }
        return "\(base) \(environment.rawValue)"
    }

    private static let genericDatabases: Set<String> = [
        "", "postgres", "mysql", "admin", "test", "defaultdb", "neondb", "railway", "verceldb", "main", "db", "database",
    ]

    private static func isAddress(_ host: String) -> Bool { HostList.isIPv4(host) || HostList.isIPv6(host) }

    /// The most dangerous environment named by any word.
    private static func hinted(in texts: [String]) -> ConnectionEnvironment? {
        var found: Set<ConnectionEnvironment> = []
        for text in texts {
            var previous = ""
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) {
                if let environment = environment(of: word, after: previous) { found.insert(environment) }
                previous = word
            }
        }
        return [.production, .staging, .development].first(where: found.contains)
    }

    private static func environment(of word: String, after previous: String) -> ConnectionEnvironment? {
        switch word {
        case "nonprod", "nonproduction": return .development
        case "preprod", "preproduction": return .staging
        case "prd", "live": return .production
        case "stage", "stg", "stag", "uat", "qa", "preview": return .staging
        case "develop", "development", "devel", "test", "testing", "sandbox", "local": return .development
        default: break
        }
        if word.hasSuffix("prod") || word.hasSuffix("production") {
            return previous == "non" ? .development : previous == "pre" ? .staging : .production
        }
        if word.hasSuffix("staging") { return .staging }
        return word.hasSuffix("dev") ? .development : nil
    }
}
