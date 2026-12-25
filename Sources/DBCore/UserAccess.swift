/// What the server lets the user of a session do, in all that it can reach. It is for what the app shows and offers: it does not say who stops
/// a change, as `ReadOnlyGuarantee` does.
public enum UserAccess: String, Sendable, Hashable, CaseIterable {
    /// The server said that the user can change nothing. When in doubt, a session does not say this.
    case readOnly
    /// It can change some data, or create something.
    case readWrite
    /// It can also change what others can do.
    case administrator
}

/// What the user can do with the rows of one table.
public struct TablePrivileges: Sendable, Hashable {
    public var canInsert: Bool
    public var canUpdate: Bool
    public var canDelete: Bool
    /// Columns that it cannot change, although it can change others.
    public var fixedColumns: Set<String>

    public init(canInsert: Bool, canUpdate: Bool, canDelete: Bool, fixedColumns: Set<String> = []) {
        self.canInsert = canInsert
        self.canUpdate = canUpdate
        self.canDelete = canDelete
        self.fixedColumns = fixedColumns
    }

    public var isReadOnly: Bool { !canInsert && !canUpdate && !canDelete }
}
