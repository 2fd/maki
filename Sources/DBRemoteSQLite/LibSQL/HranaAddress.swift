import DBCore
import Foundation

/// Where a stream lives. The server can send it to another place with `base_url`, and the token goes there too, so not every place is good.
struct HranaAddress: Sendable, Hashable {
    let url: URL
    private static let cloudDomain = ".turso.io"

    /// - Parameter isEncrypted: Only a server of this Mac can do without it, and `HTTPClient` makes sure (TUR-1).
    init(_ host: HostPort, isEncrypted: Bool) throws(DBError) {
        var parts = URLComponents()
        (parts.scheme, parts.host) = (isEncrypted ? "https" : "http", host.host.contains(":") && !host.host.hasPrefix("[") ? "[\(host.host)]" : host.host)
        if host.port != (isEncrypted ? 443 : 80) { parts.port = host.port }
        guard (1...65_535).contains(host.port), let url = parts.url, url.host(percentEncoded: false)?.isEmpty == false else { throw .connection("The host of the database is not valid.") }
        self.url = url
    }

    private init(_ url: URL) { self.url = url }

    private var host: String { url.host(percentEncoded: false)?.lowercased() ?? "" }
    var isCloud: Bool { host.hasSuffix(Self.cloudDomain) }
    var hostName: String { host.printable(limit: 100) }

    func endpoint(_ path: String) -> URL { url.appending(path: path) }

    /// Only the same host, or another one of Turso for a database of Turso, and never with less encryption.
    func following(_ text: String?) throws(DBError) -> HranaAddress {
        guard let text else { return self }
        guard let parts = URLComponents(string: text), let next = parts.url, let nextHost = parts.host?.lowercased(), !nextHost.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, ["https", "http"].contains(parts.scheme?.lowercased()) else {
            throw .connection("The server asked to go on at an address that is not valid.")
        }
        let isEncrypted = parts.scheme?.lowercased() == "https", isKnown = nextHost == host || (isCloud && nextHost.hasSuffix(Self.cloudDomain) && isEncrypted)
        guard isKnown, isEncrypted || url.scheme == "http" else {
            throw .connection("The server asked to go on at “\(nextHost.printable(limit: 100))”, and the token is only for “\(hostName)”. Nothing was sent there.")
        }
        return HranaAddress(text.hasSuffix("/") ? URL(string: String(text.trimmingSuffix { $0 == "/" })) ?? next : next)
    }
}

private extension StringProtocol {
    func trimmingSuffix(_ isTrimmed: (Character) -> Bool) -> SubSequence {
        var rest = self[...]
        while let last = rest.last, isTrimmed(last) { rest = rest.dropLast() }
        return rest
    }
}
