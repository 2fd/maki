import DBCore

/// Which server answers, as far as its catalog and dialect differ from PostgreSQL.
struct ServerIdentity: Sendable, Hashable {
    enum Family: Sendable { case postgres, cockroach, redshift }

    var family: Family
    /// PostgreSQL version whose features the server has.
    var major: Int
    var info: ServerInfo

    /// - Parameters:
    ///   - banner: What `version()` returned, e.g. `PostgreSQL 16.2 (Debian 16.2-1) on x86_64-pc-linux-gnu, …`.
    ///   - reported: The `server_version` parameter, e.g. `16.2 (Debian 16.2-1)`.
    init(banner: String, reported: String?) {
        let words = banner.split(whereSeparator: \.isWhitespace).map(String.init)
        let version = reported?.split(separator: " ").first.map(String.init) ?? words.dropFirst().first ?? ""
        major = Int(version.prefix { $0.isASCII && $0.isNumber }) ?? 0
        if words.first == "CockroachDB" {
            family = .cockroach
            let number = words.first { $0.hasPrefix("v") && $0.dropFirst().first?.isNumber == true }.map { String($0.dropFirst()) }
            info = ServerInfo(product: "CockroachDB", version: number ?? version)
        } else if let name = words.firstIndex(of: "Redshift") {
            family = .redshift
            info = ServerInfo(product: "Redshift", version: words.dropFirst(name + 1).first ?? version)
        } else if let mark = version.range(of: "-YB-") {
            family = .postgres
            info = ServerInfo(product: "YugabyteDB", version: String(version[mark.upperBound...]))
        } else {
            family = .postgres
            info = ServerInfo(product: "PostgreSQL", version: version)
        }
    }
}
