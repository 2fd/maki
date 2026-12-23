import DBCore
import Foundation

/// Compatible servers put their own name and version after the MySQL version that they imitate.
enum ServerProduct {
    static func isVitess(_ server: ServerInfo) -> Bool { server.product == "Vitess" || server.product == "PlanetScale" }

    static func info(version: String, comment: String) -> ServerInfo {
        func digits(_ text: some StringProtocol) -> String { String(text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }) }
        func text(after mark: String) -> Substring? { version.range(of: mark, options: .caseInsensitive).map { version[$0.upperBound...] } }

        if version.localizedCaseInsensitiveContains("mariadb") {
            // MariaDB 10 hides behind `5.5.5-` so that old replicas accept it.
            let real = version.hasPrefix("5.5.5-") ? version.dropFirst(6) : version[...]
            return ServerInfo(product: "MariaDB", version: digits(real))
        }
        if let version = text(after: "-TiDB-v") { return ServerInfo(product: "TiDB", version: digits(version)) }
        if let version = text(after: "mysql_aurora.") { return ServerInfo(product: "Aurora MySQL", version: digits(version)) }
        let product = if (version + comment).localizedCaseInsensitiveContains("vitess") {
            "Vitess"
        } else if comment.localizedCaseInsensitiveContains("planetscale") {
            "PlanetScale"
        } else if comment.localizedCaseInsensitiveContains("percona") {
            "Percona Server"
        } else {
            "MySQL"
        }
        let number = digits(version)
        return ServerInfo(product: product, version: number.isEmpty ? String(version.prefix(64)) : number)
    }
}
