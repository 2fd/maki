import DBCore
import Foundation

/// What the address of a server says about the service that runs it. Names are only good for advice: nothing is safe because of one.
struct ManagedService: Sendable {
    private let host: String
    private let port: Int

    init(_ server: HostPort) {
        host = server.host.lowercased()
        port = server.port
    }

    private var labels: [Substring] { host.split(separator: ".", omittingEmptySubsequences: false) }

    private var isAmazon: Bool { host.hasSuffix(".rds.amazonaws.com") || host.hasSuffix(".rds.amazonaws.com.cn") }
    /// `name.proxy-id.region.rds.amazonaws.com`. It keeps one session of the server for each client that changes its settings, and it does
    /// not take cancel requests.
    var isRDSProxy: Bool { isAmazon && labels.dropFirst().contains { $0.hasPrefix("proxy-") } }
    /// The endpoints of a cluster of Aurora: `name.cluster-id…`, `name.cluster-ro-id…` and `name.cluster-custom-id…`.
    private var isAuroraCluster: Bool { isAmazon && labels.dropFirst().contains { $0.hasPrefix("cluster-") } }

    /// For a server that did not answer in time.
    var timeoutAdvice: String? {
        guard isAuroraCluster else { return nil }
        return "Aurora is only reachable from its own network, unless it is public. And if this one pauses when nobody uses it, it needs 15 seconds or more to wake up: "
            + "this attempt woke it, so try again. The parameter “connect_timeout” gives it more time."
    }

    /// How to get past the pooler of the service, which gives each transaction any session of the server. `nil` if there is none in this address.
    var poolerAdvice: String? {
        let first = labels.first ?? ""
        // https://neon.com/docs/connect/connection-pooling
        if host.hasSuffix(".neon.tech"), first.hasSuffix("-pooler") { return "Use the same host without “-pooler”." }
        // https://supabase.com/docs/guides/database/connecting-to-postgres
        if host.hasSuffix(".pooler.supabase.com"), port == 6543 { return "Use port 5432 of the same host, where each connection has a session of its own." }
        if host.hasSuffix(".supabase.co"), port == 6543 { return "Use port 5432 of the same host." }
        // https://planetscale.com/docs/postgres/connecting/pgbouncer
        if host.hasSuffix(".psdb.cloud"), port == 6432 { return "Use port 5432 of the same host, and the user without “|” and what follows it." }
        // https://learn.microsoft.com/en-us/azure/postgresql/connectivity/concepts-pgbouncer
        if host.hasSuffix(".postgres.database.azure.com"), port == 6432 { return "Use port 5432 of the same host." }
        return nil
    }
}

/// Something in front of the server that gives each transaction any of its sessions. What belongs to a session (settings, temporary tables,
/// prepared statements) gets lost there, or reaches other clients.
struct TransactionPooler: Sendable, Hashable {
    /// How to reach the server without it.
    let advice: String

    /// Found by what it does, and not by its address.
    static let unnamed = TransactionPooler(advice: "Use the host and the port of the PostgreSQL server itself, or a pooler in session mode.")

    private init(advice: String) { self.advice = advice }

    /// `nil` when nothing says that there is one.
    init?(_ server: HostPort, parameters: [String: String]) {
        let advice = ManagedService(server).poolerAdvice
        // PgBouncer says it since 1.26.
        switch parameters["pgbouncer.pool_mode"]?.lowercased() {
        case "session": return nil
        case "transaction", "statement": self.advice = advice ?? Self.unnamed.advice
        default:
            guard let advice else { return nil }
            self.advice = advice
        }
    }

    var refusal: String {
        "This connection goes through a pooler that gives each transaction another session of the server. A dump or a restore needs one of its own, "
            + "and here its settings would also reach other clients. \(advice)"
    }

    var notice: String {
        "This connection goes through a pooler that gives each transaction another session of the server. What this statement leaves in the session can be lost "
            + "before the next one, or reach other clients. \(advice)"
    }
}

extension Authentication {
    /// What to check when a server does not take the password that a cloud made.
    var advice: String? {
        switch self {
        case .awsIAM: "Check that the database user has the role “rds_iam”, that IAM is on in the database, and that your AWS account has the permission “rds-db:connect” for this user."
        case .googleIAM: """
            Check that the user exists in the instance with IAM, in lowercase and without “.gserviceaccount.com”, and that the account of gcloud is the same one and has the \
            permission “cloudsql.instances.login”. This login is for Cloud SQL: the one of AlloyDB with IAM is not supported, so there use a password.
            """
        case .google: nil
        }
    }
}
