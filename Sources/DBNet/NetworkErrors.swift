import DBCore
import Foundation
import Network
import Security
import dnssd

enum NetworkErrors {
    static let closedByServer = DBError.connection("The server closed the connection.")
    static let closedLocally = DBError.connection("The connection is closed.")

    /// Error of an established connection.
    static func dropped(_ error: NWError) -> DBError {
        switch error {
        case .posix(.ENODATA), .posix(.ENOTCONN), .posix(.EPIPE), .posix(.ECANCELED), .tls(errSSLClosedNoNotify), .tls(errSSLClosedGraceful),
             .tls(errSSLClosedAbort):
            closedByServer
        case .posix(.ECONNRESET): .connection("The server reset the connection.")
        case .posix(.ETIMEDOUT): .connection("The server stopped answering.")
        case .tls(let status): .tls("The encrypted connection failed: \(describe(status))")
        default: .connection("The connection was lost: \(describe(error))")
        }
    }

    /// Error while connecting.
    static func unreachable(_ endpoint: HostPort, _ error: NWError) -> DBError {
        switch error {
        case .posix(.ECONNREFUSED):
            .connection("Nothing accepts connections at \(endpoint).")
        case .posix(.ETIMEDOUT):
            .connection("\(endpoint) did not answer.")
        case .posix(.EHOSTUNREACH), .posix(.ENETUNREACH), .posix(.ENETDOWN):
            .connection("There is no network route to \(endpoint).")
        case .dns(let code) where Int(code) == kDNSServiceErr_NoSuchName || Int(code) == kDNSServiceErr_NoSuchRecord:
            .connection("The host “\(endpoint.host)” does not exist.")
        case .dns:
            .connection("The host “\(endpoint.host)” could not be resolved.")
        case .tls(let status):
            .tls("The TLS handshake with \(endpoint) failed: \(describe(status))")
        default:
            .connection("Could not connect to \(endpoint): \(describe(error))")
        }
    }

    private static func describe(_ status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
    }

    private static func describe(_ error: NWError) -> String {
        if case .posix(let code) = error { return String(cString: strerror(code.rawValue)) + "." }
        return error.localizedDescription
    }
}

/// Text written by a server or a child process that ends up in an error message.
enum ServerText {
    /// One line, printable characters only, and at most `limit` characters.
    static func clean(_ text: some StringProtocol, limit: Int) -> String {
        let scalars = text.unicodeScalars.lazy.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }
        var result = String.UnicodeScalarView()
        for scalar in scalars.prefix(limit) { result.append(scalar) }
        return String(result).split(separator: " ").joined(separator: " ")
    }
}
