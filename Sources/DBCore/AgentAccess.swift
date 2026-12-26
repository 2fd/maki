/// What a request does to the data, from the least to the most (D3).
public enum AgentAction: String, Codable, CaseIterable, Sendable, Comparable {
    case read
    /// Adds or changes something, and it is known that nothing is deleted.
    case update
    /// Deletes something, or can do it. Also everything that nobody can tell.
    case delete

    public static func < (one: AgentAction, other: AgentAction) -> Bool { one.order < other.order }
    private var order: Int {
        switch self {
        case .read: 0
        case .update: 1
        case .delete: 2
        }
    }

    public var displayName: String { rawValue.capitalized }
}

/// What happens when an agent asks for an action.
public enum AgentPermission: String, Codable, CaseIterable, Sendable, Comparable {
    /// It is refused, and the user hears nothing.
    case deny
    /// The user approves each request.
    case ask
    /// It runs, and the user hears nothing.
    case allow

    public static func < (one: AgentPermission, other: AgentPermission) -> Bool { one.order < other.order }
    private var order: Int {
        switch self {
        case .deny: 0
        case .ask: 1
        case .allow: 2
        }
    }

    public var displayName: String { rawValue.capitalized }
}

/// The CLI mode of a connection: what agents can do through the command line tool (D3).
///
/// Each action has at most the permission of the one before it: who can delete can update, and who can update can read.
public struct AgentAccess: Sendable, Hashable {
    public private(set) var read: AgentPermission
    public private(set) var update: AgentPermission
    public private(set) var delete: AgentPermission

    /// An action with more than the one before it gets the same as that one.
    public init(read: AgentPermission, update: AgentPermission = .deny, delete: AgentPermission = .deny) {
        self.read = read
        self.update = min(update, read)
        self.delete = min(delete, self.update)
    }

    public static let off = AgentAccess(read: .deny)
    /// Of the new connections.
    public static let readOnly = AgentAccess(read: .ask)
    /// Everything, and the user approves each request.
    public static let readWrite = AgentAccess(read: .ask, update: .ask, delete: .ask)

    /// Taking permission from an action takes it from the ones after it too.
    public subscript(action: AgentAction) -> AgentPermission {
        get {
            switch action {
            case .read: read
            case .update: update
            case .delete: delete
            }
        }
        set {
            self = switch action {
            case .read: AgentAccess(read: newValue, update: update, delete: delete)
            case .update: AgentAccess(read: read, update: newValue, delete: delete)
            case .delete: AgentAccess(read: read, update: update, delete: newValue)
            }
        }
    }

    /// What it allows once the user approved up to `level` (APR-9): that action and the ones before it. What is denied stays so.
    public func approved(upTo level: AgentAction) -> AgentAccess {
        var access = self
        for action in AgentAction.allCases where action <= level && access[action] == .ask { access[action] = .allow }
        return access
    }

    /// The most that an action can have now.
    public func limit(of action: AgentAction) -> AgentPermission {
        switch action {
        case .read: .allow
        case .update: read
        case .delete: update
        }
    }

    /// Something can change without anybody approving it. Deleting never has more than updating, so this is about both.
    public var isDangerous: Bool { update == .allow }

    public var canChange: Bool { update != .deny }
    /// The user approves something.
    public var canAsk: Bool { AgentAction.allCases.contains { self[$0] == .ask } }

    /// The most that agents can do, with or without an approval. `nil` when they cannot use the connection.
    public var highest: AgentAction? { AgentAction.allCases.last { self[$0] != .deny } }

    /// Some action has more permission than in `other`. Then the user has to confirm it (SEC-2).
    public func exceeds(_ other: AgentAccess) -> Bool { AgentAction.allCases.contains { self[$0] > other[$0] } }

    /// With the least of both for each action.
    public func limited(to other: AgentAccess) -> AgentAccess {
        AgentAccess(read: min(read, other.read), update: min(update, other.update), delete: min(delete, other.delete))
    }

    /// The text of a read can hide a change, such as a function of the user. So its session can only read, unless whatever it hides would need no
    /// more permission than the read has (D5).
    public func needsReadOnlySession(for action: AgentAction) -> Bool { action == .read && delete < read }

    /// `read: allow, update: ask, delete: deny`
    public var summary: String { AgentAction.allCases.map { "\($0.rawValue): \(self[$0].rawValue)" }.joined(separator: ", ") }
}

extension AgentAccess: Codable {
    /// Versions without the matrix only know these, and can go on reading them (SVC-4).
    private static let names: [(name: String, access: AgentAccess)] = [("off", .off), ("readOnly", .readOnly), ("readWrite", .readWrite)]
    private var name: String? { Self.names.first { $0.access == self }?.name }

    /// Versions without the matrix would not understand it.
    public var needsMatrix: Bool { name == nil }

    private enum CodingKeys: String, CodingKey { case read, update, delete }

    public init(from decoder: any Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            guard let known = Self.names.first(where: { $0.name == name }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown access"))
            }
            self = known.access
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(read: try container.decode(AgentPermission.self, forKey: .read), update: try container.decode(AgentPermission.self, forKey: .update),
                  delete: try container.decode(AgentPermission.self, forKey: .delete))
    }

    public func encode(to encoder: any Encoder) throws {
        if let name {
            var container = encoder.singleValueContainer()
            return try container.encode(name)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(read, forKey: .read)
        try container.encode(update, forKey: .update)
        try container.encode(delete, forKey: .delete)
    }
}

extension ConnectionConfig {
    /// What the settings of the connection say: the safe mode, or a file that is only opened to read. What the server lets the user do is not here,
    /// because only a session knows it (WIN-10).
    public var isReadOnlyForUser: Bool {
        if safeMode == .readOnly { return true }
        guard case .file(let file)? = service else { return false }
        return file.isReadOnly || file.isImmutable
    }

    /// Agents never change what the user cannot change (MODE-8).
    public var withAgentsLimited: ConnectionConfig {
        guard isReadOnlyForUser, agentAccess.canChange else { return self }
        var copy = self
        copy.agentAccess[.update] = .deny
        return copy
    }

    /// The most that an action can have in this connection now.
    public func agentLimit(of action: AgentAction) -> AgentPermission { action != .read && isReadOnlyForUser ? .deny : agentAccess.limit(of: action) }
}
