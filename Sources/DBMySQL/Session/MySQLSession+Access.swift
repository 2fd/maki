import DBCore
import Foundation

extension MySQLSession {
    /// Vitess has users of its own, and the grants that it shows are the ones of the servers behind it.
    private var saysGrants: Bool { !ServerProduct.isVitess(serverInfo) }

    public func userAccess() async throws -> UserAccess? {
        guard saysGrants else { return nil }
        return try await reading {
            knownGrants = nil
            return try await grants()?.access
        }
    }

    /// Asked once for each connection to the server: they only change for the next ones, or when somebody edits them.
    private func grants() async throws -> Grants? {
        if let knownGrants, knownGrants.link == ObjectIdentifier(link) { return knownGrants.grants }
        let found = try await DumpSource(session: self, database: "", isMariaDB: serverInfo.product == "MariaDB").grants()
        knownGrants = (ObjectIdentifier(link), found)
        return found
    }

    /// Agents get the structure without this.
    func privileges(on object: ObjectRef) async throws -> TablePrivileges? {
        guard saysGrants, case .interactive = purpose, let database = object.schema ?? currentDatabase, let grants = try await grants() else { return nil }
        func allow(_ privilege: String) -> Bool { grants.allow([privilege], in: database, table: object.name) }
        // The columns also count what was granted for only some of them.
        let columns: [(name: String, privileges: Set<String>)] = try await columnPrivileges(on: object).compactMap { row in
            guard row.count == 2, let name = row[0].text, let list = row[1].text else { return nil }
            return (name, Set(list.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }))
        }
        let fixed = allow("UPDATE") ? [] : columns.filter { !$0.privileges.contains("update") }.map(\.name)
        let canUpdate = allow("UPDATE") || fixed.count < columns.count
        return TablePrivileges(canInsert: allow("INSERT") || columns.contains { $0.privileges.contains("insert") }, canUpdate: canUpdate, canDelete: allow("DELETE"),
                               fixedColumns: canUpdate ? Set(fixed) : [])
    }
}
