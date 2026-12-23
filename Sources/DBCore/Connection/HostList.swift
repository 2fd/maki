import Darwin
import Foundation

/// One entry of the host part of a connection string, before defaults apply.
struct HostToken: Hashable {
    /// Empty when the text has no host (`postgres:///db`).
    var host: String
    var port: Int?
    var isSocketPath: Bool { host.hasPrefix("/") }
}

enum HostList {
    enum Problem: Error {
        case host, port

        var error: DBError {
            switch self {
            case .host: .syntax(message: "The host is not valid. If the password has special characters, percent-encode them.", position: nil)
            case .port: .syntax(message: "The port must be a number from 1 to 65535. If the password has special characters, percent-encode them.", position: nil)
            }
        }
    }

    /// `host:port,[::1]:port,…`. Empty text gives no tokens.
    static func parse(_ text: Scalars) throws(Problem) -> [HostToken] {
        guard !text.isEmpty else { return [] }
        var tokens: [HostToken] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) { tokens.append(try token(part)) }
        return tokens
    }

    static func isIPv6(_ text: String) -> Bool {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[1].isEmpty || !parts[1].unicodeScalars.allSatisfy(isNameScalar) { return false }
        var address = in6_addr()
        return inet_pton(AF_INET6, String(parts[0]), &address) == 1
    }

    static func isIPv4(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1
    }

    static func port(_ text: Scalars) throws(Problem) -> Int {
        guard (1...5).contains(text.count), text.allSatisfy(\.isASCIIDigit), let port = Int(String(text)), (1...65535).contains(port)
        else { throw .port }
        return port
    }

    /// A leading `-` is refused because the host may end up as an argument of `ssh`.
    static func isValidName(_ host: String) -> Bool {
        guard let first = host.unicodeScalars.first, first != "-", first != ".", host.utf8.count <= 253 else { return false }
        return host.unicodeScalars.allSatisfy(isNameScalar)
    }

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCIIAlphanumeric || scalar == "-" || scalar == "." || scalar == "_"
    }

    private static func token(_ text: Scalars) throws(Problem) -> HostToken {
        if text.first == "[" {
            guard let end = text.firstIndex(of: "]") else { throw .host }
            let address = PercentEncoding.decode(text[(text.startIndex + 1)..<end]).text
            guard isIPv6(address) else { throw .host }
            return HostToken(host: address, port: try optionalPort(text[(end + 1)...]))
        }
        if text.count(where: { $0 == ":" }) > 1 {
            let address = PercentEncoding.decode(text).text
            guard isIPv6(address) else { throw .host }
            return HostToken(host: address, port: nil)
        }
        let colon = text.firstIndex(of: ":") ?? text.endIndex
        let host = PercentEncoding.decode(text[..<colon]).text
        guard host.isEmpty || host.hasPrefix("/") || isValidName(host) else { throw .host }
        return HostToken(host: host, port: try optionalPort(text[colon...]))
    }

    /// `:5432`, or `:` and nothing for the default port.
    private static func optionalPort(_ text: Scalars) throws(Problem) -> Int? {
        guard let first = text.first else { return nil }
        guard first == ":" else { throw .host }
        return text.count == 1 ? nil : try port(text.dropFirst())
    }
}

extension HostPort {
    /// True when the host is this computer.
    public var isLoopback: Bool {
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") || name == "host.docker.internal" || name == "0.0.0.0" { return true }
        if HostList.isIPv4(name) { return name.hasPrefix("127.") }
        var address = in6_addr()
        guard inet_pton(AF_INET6, name, &address) == 1 else { return false }
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        let isMappedLoopback = bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF && bytes[12] == 127
        return isMappedLoopback || (bytes[..<15].allSatisfy { $0 == 0 } && bytes[15] == 1)
    }
}
