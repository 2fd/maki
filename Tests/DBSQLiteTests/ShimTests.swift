import CSQLiteShim
import SQLite3
import Testing

/// What the driver relies on to say that a file cannot be changed (LITE-2).
@Suite struct ShimTests {
    private func withDatabase(_ body: (OpaquePointer) throws -> Void) throws {
        var handle: OpaquePointer?
        try #require(sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let database = try #require(handle)
        defer { sqlite3_close_v2(database) }
        try body(database)
    }

    @Test func turnsTheDefensiveModeOnAndConfirmsIt() throws {
        try withDatabase { database in
            var state: Int32 = -1
            #expect(csqlite_db_config(database, SQLITE_DBCONFIG_DEFENSIVE, 1, &state) == SQLITE_OK && state == 1)
            state = -1
            #expect(csqlite_db_config(database, SQLITE_DBCONFIG_DEFENSIVE, -1, &state) == SQLITE_OK && state == 1)
            // It has an effect: without it, this pragma works.
            sqlite3_exec(database, "PRAGMA writable_schema = ON; CREATE TABLE t (a)", nil, nil, nil)
            #expect(sqlite3_exec(database, "DELETE FROM sqlite_schema", nil, nil, nil) != SQLITE_OK)
        }
    }

    @Test func neverConfirmsWhatDoesNotExist() throws {
        try withDatabase { database in
            for option in [SQLITE_DBCONFIG_MAINDBNAME, SQLITE_DBCONFIG_LOOKASIDE, 0, 9_999] {
                var state: Int32 = 1
                #expect(csqlite_db_config(database, option, 1, &state) != SQLITE_OK && state == -1)
            }
            var state: Int32 = 1
            #expect(csqlite_db_config(nil, SQLITE_DBCONFIG_DEFENSIVE, 1, &state) == SQLITE_MISUSE && state == -1)
            #expect(csqlite_db_config(database, SQLITE_DBCONFIG_DEFENSIVE, 1, nil) == SQLITE_OK)
        }
    }

    @Test func transientTextIsCopied() throws {
        try withDatabase { database in
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(database, "SELECT ?1", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            var text = Array("before".utf8CString)
            sqlite3_bind_text(statement, 1, &text, -1, csqlite_transient())
            text = Array("after!".utf8CString)
            #expect(sqlite3_step(statement) == SQLITE_ROW)
            #expect(sqlite3_column_text(statement, 0).map { String(cString: $0) } == "before")
        }
    }
}
