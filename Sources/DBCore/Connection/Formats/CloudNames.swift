import Foundation

/// `project:region:instance`, which Google calls the connection name of an instance. It is not an address: only its proxy or its libraries
/// know how to get there.
struct CloudSQLInstance {
    let name: String
    var label: String { name.split(separator: ":").last.map(String.init) ?? name }

    init?(_ text: String) {
        // `example.com:project:region:instance` is a project of a domain.
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 4, text.utf8.count <= 200, parts.allSatisfy(Self.isName), Self.isRegion(parts[parts.count - 2]),
              parts.last?.unicodeScalars.first?.isASCIILetter == true else { return nil }
        name = text
    }

    /// The name in the path of a socket of the proxy: `/cloudsql/project:region:instance`.
    init?(socket path: String) {
        guard let instance = path.split(separator: "/").lazy.compactMap({ CloudSQLInstance(String($0)) }).first else { return nil }
        self = instance
    }

    static let explanation = "is the name of a Cloud SQL instance, not an address. Start the Cloud SQL Auth Proxy, and type the host and port where it listens."

    private static func isName(_ text: Substring) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.isASCIIAlphanumeric || $0 == "-" || $0 == "." }
    }

    /// `us-east1`, `northamerica-northeast2`
    private static func isRegion(_ text: Substring) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let last = parts[1].unicodeScalars.last, last.isASCIIDigit else { return false }
        return parts[0].unicodeScalars.allSatisfy(\.isASCIILetter) && parts[1].unicodeScalars.first?.isASCIILetter == true
    }
}

/// What `aws rds generate-db-auth-token` prints. It looks like an address, and it is the password of one user for 15 minutes.
struct AmazonToken {
    private let host: HostToken
    private let user: String?

    init?(_ text: Scalars) {
        guard Self.isToken(text), let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" }),
              let host = try? HostList.parse(text[..<slash]).first, !host.host.isEmpty, let question = text.firstIndex(of: "?") else { return nil }
        self.host = host
        var parameters = ConnectionParameters(query: text[(question + 1)...])
        user = parameters.take("dbuser")
    }

    static func isToken(_ text: Scalars) -> Bool {
        guard text.count > 40, text.contains("?") else { return false }
        let text = String(text)
        return text.contains("Action=connect") && text.contains("X-Amz-")
    }

    func connection() throws -> ParsedConnection {
        var draft = ConnectionDraft(engine: host.port == Engine.mysql.defaultPort ? .mysql : .postgres)
        draft.hosts = [host]
        draft.username = user
        draft.missing.insert(.password)
        draft.notes.append("This is a token of Amazon, which is a password that lasts 15 minutes. It was not kept. Choose the login with IAM, so that each connection gets a new one.")
        return try draft.finish()
    }

    static let expires = "The password is a token of Amazon that lasts 15 minutes. Choose the login with IAM instead, so that each connection gets a new one."
}

/// Certificate authorities that a connection string names by a file that is not on this Mac, and that are known anyway.
enum KnownAuthority {
    /// Where Linux, macOS, FreeBSD, Homebrew and MacPorts keep the ones that every system trusts. The panels of the services give these paths to everybody. A path
    /// that is not here is only used with the name of the server too, or refused: `CertificateVerifier` looks at what the file has.
    private static let systemFiles: Set = {
        let folders = ["/opt/homebrew/etc", "/usr/local/etc"].flatMap { folder in ["openssl@3", "openssl@1.1", "openssl", "ca-certificates"].map { "\(folder)/\($0)" } }
        return Set(folders.map { "\($0)/cert.pem" } + [
            "/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem", "/private/etc/ssl/cert.pem",
            "/etc/pki/tls/certs/ca-bundle.crt", "/etc/pki/tls/cert.pem", "/etc/pki/tls/cacert.pem", "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
            "/opt/homebrew/share/ca-certificates/cacert.pem", "/usr/local/share/ca-certificates/cacert.pem", "/usr/local/share/certs/ca-root-nss.crt",
            "/opt/local/share/curl/curl-ca-bundle.crt", "/opt/local/etc/openssl/cert.pem",
        ])
    }()

    /// Anybody can get a certificate of these: without the name of the server in it, it says nothing.
    static func isSystem(_ path: String) -> Bool {
        let path = path.replacing(/\/(\.?\/)+/, with: "/")
        // The last one is the file that Python brings, with the same authorities.
        return path == "system" || systemFiles.contains(path) || path.hasSuffix("/certifi/cacert.pem")
    }

    /// The bundles that Amazon publishes for RDS and Aurora, named without a folder as in its documentation.
    static func isAmazon(_ path: String, for host: HostPort) -> Bool {
        guard AmazonDatabaseHost.isCovered(host.host), !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        let file = (path.split(separator: "/").last ?? "").lowercased()
        return file.hasSuffix(".pem") && (file.hasSuffix("-bundle.pem") || file.hasPrefix("rds-ca-"))
    }
}

/// The names that Amazon gives to its databases, which nobody else can: Aurora, RDS and DocumentDB.
public enum AmazonDatabaseHost {
    /// Whether the authorities that come with the app are the ones of this server (PG-3).
    public static func isCovered(_ host: String) -> Bool {
        let region = host.lowercased().split(separator: ".").dropLast(3).last ?? ""
        return isName(host, endingIn: [".rds.amazonaws.com", ".docdb.amazonaws.com"]) && !region.hasPrefix("us-gov-")
    }

    /// China and GovCloud have authorities of their own, which are private too and do not come with the app.
    public static func needsOwnAuthority(_ host: String) -> Bool {
        isName(host, endingIn: [".rds.amazonaws.com", ".docdb.amazonaws.com", ".rds.amazonaws.com.cn", ".docdb.amazonaws.com.cn"]) && !isCovered(host)
    }

    private static func isName(_ host: String, endingIn domains: [String]) -> Bool {
        let host = host.lowercased()
        return domains.contains { host.hasSuffix($0) && host.count > $0.count }
    }
}

/// Paths that come in the text.
enum FilePath {
    /// `~/…` is the only thing that is replaced. The rest stays as it was written.
    static func expandingHome(_ path: String) -> String { path == "~" || path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path }
    static func isWhole(_ path: String) -> Bool { path.hasPrefix("/") }
}
