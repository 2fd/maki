import DBCore
import DBLanguage

/// The read and write concerns of the connection string. They go with the commands that do not bring their own:
/// https://github.com/mongodb/specifications/blob/master/source/read-write-concern/read-write-concern.md
struct Concerns: Sendable, Hashable {
    private let read: MongoDocument?
    private let write: MongoDocument?

    /// - Parameter option: The value of an option by its lowercase name.
    init(_ option: (String) -> String?) throws(DBError) {
        read = option("readconcernlevel").map { ["level": .string($0)] }

        var write = MongoDocument()
        if let members = option("w") {
            if let count = Int(members) {
                guard let count = Int32(exactly: count), count >= 0 else { throw Self.invalid(members, "w") }
                // Without an answer there would be no way to tell whether a change was saved, so 0 keeps the default of the server.
                if count > 0 { write["w"] = .int32(count) }
            } else {
                write["w"] = .string(members)
            }
        }
        if let journal = option("journal") {
            guard let flag = Bool(journal.lowercased()) else { throw Self.invalid(journal, "journal") }
            write["j"] = .bool(flag)
        }
        if let timeout = option("wtimeoutms") {
            guard let milliseconds = Int64(timeout), milliseconds >= 0 else { throw Self.invalid(timeout, "wTimeoutMS") }
            if milliseconds > 0 { write["wtimeout"] = .int64(milliseconds) }
        }
        self.write = write.isEmpty ? nil : write
    }

    func complete(_ command: inout MongoDocument) {
        switch command.first?.key {
        case "commitTransaction": add("writeConcern", write, to: &command)
        // Inside a transaction, the server only accepts them in the first command and in the commit.
        case _ where command["autocommit"] != nil: break
        case "insert", "update", "delete", "findAndModify", "findandmodify": add("writeConcern", write, to: &command)
        case "find", "count", "distinct": add("readConcern", read, to: &command)
        case "aggregate":
            add("readConcern", read, to: &command)
            let last = command["pipeline"]?.arrayValue?.last?.documentValue?.first?.key
            // The server refuses it in a pipeline that only reads.
            if last == "$out" || last == "$merge" { add("writeConcern", write, to: &command) }
        default: break
        }
    }

    private func add(_ name: String, _ concern: MongoDocument?, to command: inout MongoDocument) {
        if let concern, command[name] == nil { command[name] = .document(concern) }
    }

    private static func invalid(_ value: String, _ option: String) -> DBError { .unsupported("“\(value)” is not a valid \(option).") }
}
