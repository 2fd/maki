/// What a restore that fails, or that somebody stops, leaves in the database (DMP-9). It depends on who runs the file, and not only on the engine.
public enum RestoreUndo: Sendable, Hashable, CaseIterable {
    /// Nothing.
    case whole
    /// Nothing, unless the file has statements that do not work inside a transaction. The warnings of its inspection say so.
    case unlessWarned
    /// Nothing after a failure. But the service goes on with a file that it already has, also when somebody stops here.
    case onlyFailures
    /// The parts that were saved, if the server did not keep one transaction for the whole file.
    case inParts
    /// Everything that it did.
    case nothing
}

extension ServiceKind {
    public var restoreUndo: RestoreUndo {
        switch self {
        case .sqlite: .whole
        case .postgres: .unlessWarned
        case .d1: .onlyFailures
        case .turso: .inParts
        case .mysql, .bigquery, .redis, .memcached, .mongodb: .nothing
        }
    }
}
