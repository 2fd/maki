import DBCore
import DBDesign

/// What the server lets the user do with these rows (WIN-10). When it does not say it, everything is offered, and saving finds out.
extension TableTabModel {
    private var privileges: TablePrivileges? { structure.value?.privileges }
    var canInsert: Bool { privileges?.canInsert ?? true }
    var canUpdate: Bool { privileges?.canUpdate ?? true }

    func canUpdate(_ column: String) -> Bool { canUpdate && privileges?.fixedColumns.contains(column) != true }

    /// A row that is not saved yet only needs to be inserted.
    func canChange(_ row: Int) -> Bool { staged.status(of: row) == .inserted ? canInsert : canUpdate }
    func canDelete(_ row: Int) -> Bool { staged.status(of: row) == .inserted || privileges?.canDelete ?? true }

    func canEdit(_ column: String, in row: Int) -> Bool { staged.status(of: row) == .inserted ? canInsert : canUpdate(column) }

    /// For a table where only some changes are allowed: what is missing.
    var missingPrivileges: String? {
        guard isEditable, let privileges else { return nil }
        let missing = [privileges.canInsert ? nil : "add", privileges.canUpdate ? nil : "change", privileges.canDelete ? nil : "delete"].compactMap(\.self)
        guard !missing.isEmpty else { return nil }
        return "Cannot \(missing.joined(separator: " or ")) \(rowNoun.plural)"
    }
}
