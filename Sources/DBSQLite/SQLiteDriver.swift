import DBCore
import Darwin
import System

/// SQLite files of this Mac (LITE-*).
public enum SQLiteDriver {
    /// Opens the file of `config`. It never makes one.
    /// - Parameters:
    ///   - config: Its endpoint is `.file`. If the file has a mark and it is another one now, nothing opens.
    ///   - connectTimeout: How long it waits for a file that somebody else is using.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, connectTimeout: Duration) async throws -> any DatabaseSession {
        guard case .file(let file) = config.endpoint else { throw ConnectionProblem.wrongService }
        return try await SQLiteSession.open(file, purpose: purpose, connectTimeout: connectTimeout)
    }

    /// Whether a session of this process has this very file open, by any of its names. Closing any descriptor of it takes away the locks of the session, so
    /// a descriptor that comes from somebody else must stay open until this is false.
    public static func isOpen(_ file: FileDescriptor) -> Bool {
        var status = stat()
        return fstat(file.rawValue, &status) == 0 && OpenDatabases.contains(DatabaseFile.Identity(status))
    }

    // MARK: Requests that somebody approves

    /// The file with its mark (`SQLiteFile.mark`), as it is now. Ask for it when a request is planned, and make it part of what is approved. It is only for
    /// that: a `git checkout` or a migration can put another file in the same place, and nothing is wrong then.
    ///
    /// It waits for the disk, which can be on the network.
    /// - Throws: `DBError.file` for a file that no session of an agent opens, such as the one of a link.
    public static func marked(_ file: SQLiteFile) throws(DBError) -> SQLiteFile {
        let found = try DatabaseFile(file.path)
        try found.checkIsTheOnlyOne()
        var file = file
        file.mark = found.mark
        return file
    }
}
