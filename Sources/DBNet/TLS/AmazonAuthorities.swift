import DBCore
import Foundation

/// The authorities that sign the certificates of Aurora, RDS and DocumentDB (PG-3). They are private: macOS does not know them.
///
/// They count for the hosts of `AmazonDatabaseHost.isCovered`, whose names nobody but Amazon can give out. RDS Proxy has them too, with a certificate
/// of a public authority. Their text is in `AmazonAuthoritiesSource.swift`, which a script writes from the file that Amazon publishes.
enum AmazonAuthorities {
    static let certificates = PEMCertificates.parse(source)
}
