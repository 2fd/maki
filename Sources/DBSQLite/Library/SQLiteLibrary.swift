import CSQLiteShim
import DBCore
import SQLite3

/// The SQLite of this macOS. Its number of version says little, because Apple ships one between two releases: what matters is asked to the
/// library itself. The `sqlite3` tool has a copy of its own, so it is not a way to know.
enum SQLiteLibrary {
    static let version = String(cString: sqlite3_libversion())
    /// As in `2026-04-09 12:25:13 8fa8248…`.
    static let sourceID = String(cString: sqlite3_sourceid())

    static let info = ServerInfo(product: "SQLite", version: version)

    /// Two connections that write or empty the log of a WAL file at the same instant can damage it in the versions before March 13, 2026.
    /// Nobody knows whether Apple fixed it in an older one, so there this app never empties the log.
    /// https://www.sqlite.org/wal.html#walresetbug
    static let canEmptyLogs = canEmptyLogs(sourceID: sourceID)
    static func canEmptyLogs(sourceID: String) -> Bool { sourceID.prefix(10) >= "2026-03-13" }

    /// Without any mutex, not even two connections in two threads are safe.
    static let isThreadSafe = sqlite3_threadsafe() != 0

    /// A row is whole in memory before anybody can look at it, and a view of a few bytes can make one of a terabyte. The limit is of the connections of this thread
    /// together, for everything that comes after.
    /// - Returns: Whether there is one.
    @discardableResult
    static func limitMemory(to bytes: Int64) -> Bool { csqlite_memory_limit(bytes) != 0 }
    /// For a copy or a restore, whose values can be longer than the ones that somebody looks at.
    static let memoryOfCopies: Int64 = 4 << 30
}
