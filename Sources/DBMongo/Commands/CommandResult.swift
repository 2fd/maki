import DBCore
import DBLanguage

/// Reads replies that have no cursor.
enum CommandResult {
    /// - Throws: `ServerFailure` when some of the writes failed.
    static func interpret(_ reply: MongoDocument, of command: MongoCommand, rowLimit: Int?) throws -> ResultSet {
        switch command.kind {
        case .insert, .update, .delete:
            try checkWrites(in: reply)
            return written(reply, kind: command.kind)
        case .findAndModify:
            var result = documents([reply["value"]].compactMap { $0?.documentValue }, limit: rowLimit)
            result.affectedRows = reply["lastErrorObject"]?.documentValue?["n"]?.integerValue.map(Int.init(clamping:))
            result.notices += concerns(in: reply)
            return result
        case .count, .countDocuments: return count(DBValue(reply["n"] ?? 0))
        case .distinct:
            let field = command.body["key"]?.stringValue ?? "value"
            return values(reply["values"]?.arrayValue ?? [], field: field, limit: rowLimit)
        case .listDatabases:
            return documents((reply["databases"]?.arrayValue ?? []).compactMap(\.documentValue), limit: rowLimit)
        case .find, .aggregate, .listCollections, .listIndexes, .explain, .other:
            // Replica sets add these to every reply; they say nothing about the command.
            return documents([MongoDocument(reply.filter { $0.key != "$clusterTime" && $0.key != "operationTime" })], limit: nil)
        }
    }

    static func count(_ value: DBValue) -> ResultSet {
        ResultSet(columns: [ResultColumn(name: "count", typeName: "long", kind: .integer)], rows: [[value]])
    }

    /// The first error of a write, with what was done before it.
    static func checkWrites(in reply: MongoDocument) throws {
        guard let details = reply["writeErrors"]?.arrayValue?.first?.documentValue else { return }
        let done = reply["n"]?.integerValue ?? 0
        throw ServerFailure(details: details, detail: done == 0 ? nil : "\(done) \(done == 1 ? "document was" : "documents were") written.", in: reply)
    }

    private static func written(_ reply: MongoDocument, kind: MongoCommand.Kind) -> ResultSet {
        let matched = reply["n"]?.integerValue ?? 0
        let modified = reply["nModified"]?.integerValue ?? 0
        let upserted = reply["upserted"]?.arrayValue ?? []
        let (affected, tag) = switch kind {
        case .insert: (matched, "\(matched) inserted")
        case .delete: (matched, "\(matched) deleted")
        // The server counts upserted documents as matched too.
        default: (modified &+ Int64(upserted.count), "\(matched &- Int64(upserted.count)) matched, \(modified) modified"
            + (upserted.isEmpty ? "" : ", \(upserted.count) upserted"))
        }
        return ResultSet(affectedRows: Int(clamping: affected), commandTag: tag, notices: concerns(in: reply))
    }

    /// The write was done, but it did not reach as many members as asked.
    private static func concerns(in reply: MongoDocument) -> [String] {
        guard let failure = WriteOutcome.missingConfirmation(in: reply) else { return [] }
        return ["The write was applied, but not confirmed by the replica set: \(failure.error.message)"]
    }

    private static func documents(_ documents: [MongoDocument], limit: Int?) -> ResultSet {
        var grid = DocumentGrid()
        for document in documents.prefix(max(0, limit ?? .max)) { grid.append(document) }
        var result = grid.result()
        result.isTruncated = limit.map { documents.count > $0 } ?? false
        return result
    }

    private static func values(_ values: [MongoValue], field: String, limit: Int?) -> ResultSet {
        let kept = values.prefix(max(0, limit ?? .max))
        var type = TypeSummary(name: field, first: .null)
        for value in kept { type.add(value) }
        return ResultSet(columns: [type.resultColumn], rows: kept.map { [DBValue($0)] }, isTruncated: kept.count < values.count)
    }
}
