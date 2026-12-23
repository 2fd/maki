import DBCore
import DBNet
import Foundation

/// What the connection string says about how to connect and log in, with the meaning that libpq gives to it (PG-2).
struct LoginParameters: Sendable {
    var applicationName: String?
    /// As written, because only the server knows what it means. Poolers refuse most of what it can have.
    var options: String?
    /// Without the parameter it is `disable`, which every server and proxy takes. libpq uses `prefer`.
    var channelBinding = ChannelBinding.disable
    /// `sslnegotiation=direct`
    var startsWithTLS = false
    var serverKind = ServerKind.any
    /// `nil` when it says nothing, or nothing that makes sense.
    var connectTimeout: Duration?
    var hostaddr: String?

    /// - Throws: When a parameter that protects the connection has a value that this app does not know (SVC-2).
    init(_ config: ConnectionConfig) throws(DBError) {
        applicationName = config.options["application_name"]
        options = try Self.value("options", in: config)
        hostaddr = try Self.value("hostaddr", in: config)
        // libpq had this minimum for years: less than that is a mistake in the unit, or fails with any server that is not near.
        connectTimeout = ConnectTimeout.parse(try Self.value("connecttimeout", in: config)).map { max($0, .seconds(2)) }
        if let name = try Self.value("channelbinding", in: config)?.lowercased() {
            guard let binding = ChannelBinding(rawValue: name) else { throw Self.unknown("channel_binding", ChannelBinding.allCases.map(\.rawValue)) }
            channelBinding = binding
        }
        switch try Self.value("sslnegotiation", in: config)?.lowercased() {
        case nil, "postgres": break
        case "direct": startsWithTLS = true
        case _?: throw Self.unknown("sslnegotiation", ["postgres", "direct"])
        }
        if let name = try Self.value("targetsessionattrs", in: config)?.lowercased() {
            guard let kind = ServerKind(rawValue: name) else { throw Self.unknown("target_session_attrs", ServerKind.names) }
            serverKind = kind
        } else if let name = try Self.value("targetservertype", in: config) {
            guard let kind = ServerKind(jdbc: name) else { throw Self.unknown("targetServerType", ["any", "primary", "secondary", "preferSecondary"]) }
            serverKind = kind
        }
        if channelBinding == .require, config.authentication != nil {
            throw .authentication("A login with a cloud account sends its password as it is, and channel binding does not allow that. Remove “channel_binding”.")
        }
    }

    /// - Parameter name: Without `-` nor `_`, which every client writes in its own way.
    private static func value(_ name: String, in config: ConnectionConfig) throws(DBError) -> String? {
        let values = Set(config.options.filter { $0.key.lowercased().filter { $0 != "-" && $0 != "_" } == name }
            .map { $0.value.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        guard values.count < 2 else { throw .unsupported("The connection has two values for the same parameter: “\(name)”. Leave only one.") }
        return values.first
    }

    private static func unknown(_ parameter: String, _ values: [String]) -> DBError {
        .unsupported("“\(parameter)” has a value that this app does not know. It can be \(values.dropLast().joined(separator: ", ")) or \(values.last ?? "").")
    }
}

/// `target_session_attrs`: which one of the servers of the connection is good.
enum ServerKind: String, Sendable, CaseIterable {
    case any, primary, standby
    case readWrite = "read-write"
    case readOnly = "read-only"
    case preferStandby = "prefer-standby"
    /// Only the driver of Java has it.
    case preferPrimary

    static var names: [String] { allCases.filter { $0 != .preferPrimary }.map(\.rawValue) }

    /// `targetServerType` of the driver of Java, which had other names before.
    init?(jdbc name: String) {
        switch name.lowercased() {
        case "any": self = .any
        case "primary", "master": self = .primary
        case "secondary", "slave": self = .standby
        case "prefersecondary", "preferslave": self = .preferStandby
        case "preferprimary": self = .preferPrimary
        default: return nil
        }
    }

    enum Trait { case standby, readOnly }

    /// What to find out of a server to know if it fits. `nil` when any does.
    var trait: Trait? {
        switch self {
        case .any: nil
        case .primary, .standby, .preferStandby, .preferPrimary: .standby
        case .readWrite, .readOnly: .readOnly
        }
    }

    /// - Parameter hasTrait: Whether the server has `trait`.
    func fit(hasTrait: Bool) -> ServerSearch.Fit {
        switch self {
        case .any: .good
        case .primary: hasTrait ? .wrong("The server is a standby, and the connection asks for a primary.") : .good
        case .standby: hasTrait ? .good : .wrong("The server is not a standby, and the connection asks for one.")
        case .readWrite: hasTrait ? .wrong("The server only takes reads, and the connection asks for one that takes changes (read-write).") : .good
        case .readOnly: hasTrait ? .good : .wrong("The server takes changes, and the connection asks for one that only takes reads (read-only).")
        case .preferStandby: hasTrait ? .good : .lastResort
        case .preferPrimary: hasTrait ? .lastResort : .good
        }
    }
}
