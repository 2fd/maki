import Foundation

/// Guesses for the form, from the host and the database name. Never from credentials.
enum ConnectionSuggestions {
    static func environment(host: HostPort, database: String?) -> (environment: ConnectionEnvironment, note: String?) {
        // `.dev` is a public suffix: `db.shop.dev` says nothing about the environment.
        let name = host.host.lowercased().hasSuffix(".dev") ? String(host.host.dropLast(4)) : host.host
        // The proxy of Cloud SQL is on this Mac, and the server is not.
        return environment(isLocal: host.isLoopback && CloudSQLInstance(socket: host.host) == nil, hints: [name, database ?? ""])
    }

    static func environment(isLocal: Bool, hints: [String]) -> (environment: ConnectionEnvironment, note: String?) {
        let hint = hinted(in: hints)
        if isLocal {
            return (.local, hint == .production ? "It is on this Mac, but the name suggests production. Check the environment." : nil)
        }
        if let hint { return (hint, nil) }
        return (.development, "Nothing in the names tells the environment. It is set to Development.")
    }

    static func name(engine: Engine, host: HostPort, database: String?, environment: ConnectionEnvironment) -> String {
        let base: String?
        if let database, engine != .redis, !genericDatabases.contains(database.lowercased()) {
            base = String(database.prefix(60))
        } else if let instance = CloudSQLInstance(socket: host.host) {
            base = instance.label
        } else if host.host.isEmpty {
            base = nil
        } else if host.isLoopback {
            return "Local \(engine.displayName)"
        } else {
            base = HostList.isAddress(host.host) ? nil : host.host.split(separator: ".").first.map(String.init)
        }
        return name(base: base, fallback: engine.displayName, environment: environment)
    }

    static func name(base: String?, fallback: String, environment: ConnectionEnvironment) -> String {
        let base = base.flatMap { $0.isEmpty ? nil : String($0.prefix(60)) } ?? fallback
        // Otherwise the staging and production copies of a database would get the same name.
        guard environment == .production || environment == .staging, hinted(in: [base]) == nil else { return base }
        return "\(base) \(environment.rawValue)"
    }

    private static let genericDatabases: Set<String> = [
        "", "postgres", "mysql", "admin", "test", "defaultdb", "neondb", "railway", "verceldb", "main", "db", "database",
    ]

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
