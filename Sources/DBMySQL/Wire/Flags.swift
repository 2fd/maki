/// Capability flags of the handshake that this client uses or checks.
struct Capabilities: OptionSet, Sendable, Hashable {
    let rawValue: UInt32

    static let longPassword = Self(rawValue: 1 << 0)
    /// Updates report the rows they matched, not the rows they changed: saving a value equal to the old one counts (DAT-5).
    static let foundRows = Self(rawValue: 1 << 1)
    static let longFlag = Self(rawValue: 1 << 2)
    static let connectWithDatabase = Self(rawValue: 1 << 3)
    static let localFiles = Self(rawValue: 1 << 7)
    static let protocol41 = Self(rawValue: 1 << 9)
    static let interactive = Self(rawValue: 1 << 10)
    static let ssl = Self(rawValue: 1 << 11)
    static let transactions = Self(rawValue: 1 << 13)
    static let secureConnection = Self(rawValue: 1 << 15)
    static let multiStatements = Self(rawValue: 1 << 16)
    static let multiResults = Self(rawValue: 1 << 17)
    static let pluginAuth = Self(rawValue: 1 << 19)
    static let connectAttributes = Self(rawValue: 1 << 20)
    static let pluginAuthLengthEncodedData = Self(rawValue: 1 << 21)
    static let sessionTrack = Self(rawValue: 1 << 23)
    static let deprecateEOF = Self(rawValue: 1 << 24)

    static let required: Self = [.protocol41, .secureConnection]

    /// What to ask from a server that offers `offered`. Leaves out multiple statements, so that one message never runs more
    /// than one statement, and local files, so that the server cannot ask for one.
    static func negotiated(offered: Self, hasDatabase: Bool, isInteractive: Bool, usesTLS: Bool) -> Self {
        var wanted: Self = [
            .longPassword, .foundRows, .longFlag, .protocol41, .transactions, .secureConnection, .multiResults, .pluginAuth,
            .connectAttributes, .pluginAuthLengthEncodedData, .deprecateEOF,
        ]
        if hasDatabase { wanted.insert(.connectWithDatabase) }
        if isInteractive { wanted.insert(.interactive) }
        if usesTLS { wanted.insert(.ssl) }
        return wanted.intersection(offered)
    }
}

/// Status flags that end every successful response.
struct ServerStatus: OptionSet, Sendable, Hashable {
    let rawValue: UInt16

    static let inTransaction = Self(rawValue: 1 << 0)
    static let autocommit = Self(rawValue: 1 << 1)
    static let moreResults = Self(rawValue: 1 << 3)
    static let inReadOnlyTransaction = Self(rawValue: 1 << 13)
}

/// Error numbers that change what the client does.
enum ServerErrorCode {
    static let queryInterrupted: Set = ["1317"]
    /// Larger than `max_allowed_packet`.
    static let messageTooLarge = "1153"
    /// MySQL `max_execution_time` and MariaDB `max_statement_time`.
    static let timeLimit: Set = ["3024", "1969"]
    /// Wrong password, no access to the database, no password given, expired password, locked account, and failures of the
    /// authentication plugins.
    static let authentication: Set = ["1044", "1045", "1251", "1524", "1698", "1862", "3118", "4151"]
    /// No access to the database, and a database that does not exist.
    static let unavailableDatabase: Set = ["1044", "1049"]
    /// The user may not read something: no access to the database, a table, a column or a routine, or a privilege is missing.
    static let forbidden: Set = ["1044", "1142", forbiddenColumn, missingPrivilege, "1370"]
    static let forbiddenColumn = "1143"
    /// One of the whole server, such as the one to create something in the name of another account.
    static let missingPrivilege = "1227"
    /// The table was altered after the transaction started.
    static let changedDefinition = "1412"
    /// A view that uses something that is gone or that its definer may not read, or whose definer is gone.
    static let unusableView: Set = ["1356", "1449"]
    /// As warnings of a statement that worked, they do not mean that the database has something else than what the statement says.
    static let harmless: Set = [
        "1031", // `DISABLE KEYS` in an engine that does not need it.
        "1592", // A statement that a replica could run in another way.
        "1831", // Two equal indexes.
        // Syntax, modes and character sets that will not exist in a later version.
        "1287", "1681", "3090", "3135", "3719", "3720", "3777", "3778", "3779", "3856", "3858", "3859", "3860", "3861", "3956", "3962", "3963", "3964", "3965",
    ]
    /// As warnings, they say that the server stored something else than the value it got. Strict mode turns them into errors.
    static let alteredValue: Set = ["1048", "1263", "1264", "1265", "1292", "1364", "1366", "1406", "1411", "1423", "1441"]
}
