import DBCore
import Foundation

actor DemoMongoSession: DemoSession {
    nonisolated let engine = Engine.mongodb
    nonisolated let purpose: SessionPurpose
    nonisolated let link: DemoLink
    private let server: DemoServer<DemoDocumentStore>
    private var database: String

    init(purpose: SessionPurpose, link: DemoLink, server: DemoServer<DemoDocumentStore>) {
        self.purpose = purpose
        self.link = link
        self.server = server
        database = server.home
    }

    var serverInfo: ServerInfo { .demo(engine) }
    var currentDatabase: String? { database }
    func userAccess() -> UserAccess? { .readWrite }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await link.send(.execute, timeout: options.timeout)
        return try server.read(database) { try run(text, in: $0) }.map { $0.finished(rowLimit: options.rowLimit) }
    }

    func listDatabases() async throws -> [String] {
        try await link.send(.listDatabases)
        return server.names
    }

    func useDatabase(_ name: String) async throws {
        try await link.send(.useDatabase)
        guard server.contains(name) else { throw DBError.server(ServerError(message: "Database \(name) does not exist", code: "NamespaceNotFound")) }
        database = name
    }

    func listSchemas() async throws -> [String] {
        try await link.send(.listSchemas)
        return []
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await link.send(.listObjects)
        return try server.read(database) { $0.objects }
    }

    func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        try await link.send(.describe)
        return try server.read(database) { try $0.structure(of: object) }
    }

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        try await link.send(.browse)
        return try server.read(database) { try $0.browse(request) }.finished()
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await link.send(.count)
        return try server.read(database) { try $0.count(object, filter: filter) }
    }

    func preview(_ changes: ChangeSet) async throws -> [String] { try DemoDocumentStore.statements(for: changes) }

    func apply(_ changes: ChangeSet) async throws {
        try await link.send(.apply)
        guard !purpose.isReadOnly else { throw Self.readOnly }
        try server.transaction(database) { try $0.apply(changes) }
    }

    // MARK: Shell

    private static let readOnly = DBError.unsupported("This session is read-only.")

    /// Understands `find` with a filter, one sort field and a limit, and `countDocuments`. The rest gets a sample result.
    private nonisolated func run(_ text: String, in store: DemoDocumentStore) throws -> [ResultSet] {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text.removeLast() }
        guard !text.isEmpty else { return [] }
        if let match = text.wholeMatch(of: /(?s)db\.([\w-]+)\.countDocuments\((.*)\)/) {
            let count = try store.count(ObjectRef(name: String(match.1), kind: .collection), filter: .raw(String(match.2)))
            return [ResultSet(columns: [ResultColumn(name: "count", typeName: "int", kind: .integer)], rows: [[.int(Int64(count.value))]])]
        }
        if let match = text.wholeMatch(of: /(?s)db\.([\w-]+)\.find\((.*?)\)(?:\.sort\(([^()]*)\))?(?:\.limit\((\d+)\))?/),
           let sort = try? sortOrder(match.3.map(String.init)) {
            let request = BrowseRequest(object: ObjectRef(name: String(match.1), kind: .collection), filter: .raw(String(match.2)), sort: sort,
                                        limit: match.4.flatMap { Int($0) } ?? .max)
            return [try store.browse(request)]
        }
        if let match = text.firstMatch(of: /^db\.[\w-]+\.(insert|update|replace|delete|drop|create|rename|bulkWrite|findOneAnd)/) {
            guard !purpose.isReadOnly else { throw Self.readOnly }
            return [ResultSet(affectedRows: 1, commandTag: "\(match.1)", notices: ["Demo data: the command was accepted but nothing changed."])]
        }
        var sample = try store.objects.first.map { try store.browse(BrowseRequest(object: $0.ref, limit: 20)) } ?? ResultSet()
        sample.notices = ["Demo data: this is a sample result. The command was not evaluated."]
        return [sample]
    }

    /// `nil` when there is more than one field: their order is lost while parsing.
    private nonisolated func sortOrder(_ text: String?) throws -> [DBCore.SortOrder]? {
        guard let text else { return [] }
        guard let fields = try JSONValue.parse(text, allowsShellSyntax: true).fields, fields.count == 1, let field = fields.first else { return nil }
        return [DBCore.SortOrder(column: field.key, ascending: field.value != .int(-1))]
    }
}
