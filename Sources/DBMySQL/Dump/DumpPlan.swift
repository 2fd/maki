import DBCore
import Foundation

/// What of a database goes in a copy, and what its report must say that does not.
struct DumpPlan {
    private(set) var sequences: [DumpSource.Relation] = []
    private(set) var tables: [DumpSource.Relation] = []
    private(set) var views: [DumpSource.Relation] = []
    /// Triggers, then routines. They go after the rows, so that no trigger acts on them.
    private(set) var code: [DumpSource.Code] = []
    private(set) var events: [DumpSource.Code] = []
    private(set) var warnings: [String] = []

    var count: Int { sequences.count + tables.count + views.count + code.count + events.count }

    /// The ones of the server itself. A copy of `mysql` would have the passwords of its users.
    private static let systemDatabases: Set = ["information_schema", "mysql", "ndbinfo", "performance_schema", "sys"]

    static func checkDatabase(_ name: String?) throws -> String {
        guard let name else { throw DBError.unsupported("Choose a database first.") }
        guard !systemDatabases.contains(name.lowercased()) else {
            throw DBError.unsupported("The database “\(name)” belongs to the server, so it cannot be copied or restored.")
        }
        return name
    }

    init(_ request: DumpRequest, database: String, source: DumpSource) async throws {
        let (relations, unknown) = try await source.relations()
        let grants = try await source.grants()
        var chosen = relations
        if let objects = request.objects {
            chosen = try Self.choose(objects, of: relations, unknown: unknown, database: database)
            if request.content != .dataOnly {
                warnings.append("Only the chosen tables, their triggers and the chosen views are in the copy. Other tables, procedures and functions that they use are not.")
            }
        } else {
            if !unknown.isEmpty { warnings.append(Self.notKnown(unknown)) }
            if grants?.allow(Self.relationPrivileges, in: database) != true {
                warnings.append("This user may not see all the tables and views of the database. "
                    + "The server does not say which ones it hides, and they are not in the copy.")
            }
        }
        sequences = chosen.filter { $0.kind == .sequence }
        tables = chosen.filter { $0.kind == .table }
        views = chosen.filter { $0.kind == .view }
        if request.content == .dataOnly {
            if request.objects != nil, !views.isEmpty {
                warnings.append("Not in the copy, because a view has no data of its own: \(quotedList(views.map(\.name))).")
            }
            views = []
        } else {
            try await addCode(isWhole: request.objects == nil, all: Set(relations.map(\.name)), grants: grants, database: database, source: source)
        }
        if count == 0 { warnings.append("The copy is empty: there is nothing to copy in the database “\(database)”.") }
    }

    /// With any of them, the lists of tables are complete.
    private static let relationPrivileges: Set = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "REFERENCES", "TRIGGER", "SHOW VIEW", "CREATE VIEW",
    ]
    /// The same for the lists of routines.
    private static let routinePrivileges: Set = ["SHOW_ROUTINE", "SHOW CREATE ROUTINE", "EXECUTE", "CREATE ROUTINE", "ALTER ROUTINE"]

    private static func choose(_ objects: [ObjectRef], of relations: [DumpSource.Relation], unknown: [String], database: String) throws -> [DumpSource.Relation] {
        guard !objects.isEmpty else { throw DBError.unsupported("There is nothing to copy: no table was chosen.") }
        if let other = objects.first(where: { $0.schema != nil && $0.schema != database }) {
            throw DBError.unsupported("“\(other.qualifiedName)” is not in the database “\(database)”. Only one database can be copied at a time.")
        }
        // Swift takes “é” as the same text in both of its forms, and MySQL does not.
        let wanted = Set(objects.map { Array($0.name.utf8) })
        let chosen = relations.filter { wanted.contains(Array($0.name.utf8)) }
        let missing = wanted.subtracting(chosen.map { Array($0.name.utf8) }).map { String(decoding: $0, as: UTF8.self) }.sorted()
        guard missing.isEmpty else {
            if let name = missing.first(where: unknown.contains) { throw DBError.unsupported("“\(name)” is of a type that this app cannot copy.") }
            throw DBError.server(ServerError(message: "The database “\(database)” does not have \(quotedList(missing)), or this user cannot see it.", code: "1146"))
        }
        return chosen
    }

    private mutating func addCode(isWhole: Bool, all: Set<String>, grants: Grants?, database: String, source: DumpSource) async throws {
        var doubtful: [String] = []
        let names = Set(tables.map(\.name)), foldedNames = Set(names.map { $0.lowercased() })
        // Servers that ignore case can write the table of a trigger in another way.
        func isIncluded(_ table: String) -> Bool { isWhole || names.contains(table) || (!all.contains(table) && foldedNames.contains(table.lowercased())) }
        if isWhole || !names.isEmpty {
            code += try await list("triggers", source.triggers)?.filter { isIncluded($0.table ?? "") } ?? []
            let isComplete = isWhole ? grants?.allow(["TRIGGER"], in: database) == true
                : names.allSatisfy { grants?.allow(["TRIGGER"], in: database, table: $0) == true }
            if !isComplete { doubtful.append("triggers") }
        }
        if isWhole {
            if let (known, unknown) = try await list("procedures and functions", source.routines) {
                code += known
                if !unknown.isEmpty { warnings.append(Self.notKnown(unknown)) }
            }
            let libraries = try await source.libraries()
            if !libraries.isEmpty {
                warnings.append("Not in the copy, because this app does not copy libraries: \(quotedList(libraries)). "
                    + "The procedures and functions that import them cannot be restored without them.")
            }
            events = try await list("events", source.events) ?? []
            if grants?.allow(Self.routinePrivileges, in: database) != true, grants?.allowEverywhere("SELECT") != true { doubtful.append("procedures and functions") }
            if grants?.allow(["EVENT"], in: database) != true { doubtful.append("events") }
        }
        if !doubtful.isEmpty {
            warnings.append("This user may not see all the \(doubtful.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))). "
                + "The server does not say which ones it hides, and they are not in the copy.")
        }
    }

    /// `nil`, and a warning, when the server refuses to answer.
    private mutating func list<Value>(_ things: String, _ read: () async throws -> Value) async throws -> Value? {
        do {
            return try await read()
        } catch DBError.server(let error) {
            warnings.append("Not in the copy, because the server could not list them: \(things). \(error.message)")
            return nil
        }
    }

    private static func notKnown(_ names: [String]) -> String { "Not in the copy, because this app does not know what they are: \(quotedList(names))." }
}
