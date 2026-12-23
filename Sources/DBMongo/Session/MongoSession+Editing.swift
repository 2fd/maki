import DBCore
import DBLanguage
import Foundation

extension MongoSession {
    public func preview(_ changes: ChangeSet) async throws -> [String] {
        try changes.changes.map { try DocumentChange($0, in: changes).text }
    }

    /// One change is atomic by itself. Several go in a transaction when the server has them; if not, they run in order and
    /// an error says what was already applied.
    public func apply(_ changes: ChangeSet) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        guard changes.object.kind.isEditable else { throw DBError.unsupported("“\(changes.object.name)” cannot be edited.") }
        let writes = try changes.changes.map { try DocumentChange($0, in: changes) }
        // Fail before the first write when a later one cannot be sent.
        for write in writes { _ = try BSONEncoder.encode(write.command) }
        guard !writes.isEmpty else { return }

        let writer = ChangeWriter(database: database)
        let supportsTransactions = await link.server.supportsTransactions
        try await link.run { operation in
            if writes.count > 1, supportsTransactions, try await writer.applyInTransaction(writes, operation) { return }
            try await writer.applyInOrder(writes, operation)
        }
    }
}

private struct ChangeWriter: Sendable {
    private static let commitTimeout = Duration.seconds(30)
    private static let abortTimeout = Duration.seconds(5)

    let database: String

    /// https://github.com/mongodb/specifications/blob/master/source/transactions/transactions.md
    /// - Returns: False when the server has no transactions after all. Nothing was written then.
    func applyInTransaction(_ writes: [DocumentChange], _ operation: MongoLink.Operation) async throws -> Bool {
        let session: MongoDocument = [
            "lsid": ["id": .binary(withUnsafeBytes(of: UUID().uuid) { Data($0) }, subtype: 4)], "txnNumber": .int64(1), "autocommit": false,
        ]
        func inSession(_ command: MongoDocument) -> MongoDocument { MongoDocument(command.fields + session.fields) }
        func abort() async {
            _ = try? await operation.call(inSession(["abortTransaction": 1]), database: "admin", .always(within: Self.abortTimeout), .harmless)
        }
        do {
            for (index, write) in writes.enumerated() {
                var command = inSession(write.command)
                if index == 0 { command["startTransaction"] = true }
                do {
                    try check(try await operation.call(command, database: database, index == 0 ? .first : .next, .harmless))
                } catch let failure as ServerFailure where index == 0 && failure.code.map(ServerFailure.Code.noTransactions.contains) == true {
                    return false
                } catch Rejection.noMatch {
                    throw DBError.conflict("\(position(index, writes)) did not find its document: it was changed or deleted. Nothing was saved.")
                }
            }
        } catch {
            await abort()
            // Without a commit, the server discards the transaction.
            if case .connection(let reason)? = error as? DBError { throw DBError.connection("Nothing was saved. \(reason)") }
            throw error
        }
        do {
            let reply = try await operation.call(inSession(["commitTransaction": 1]), database: "admin", .always(within: Self.commitTimeout), .commit)
            if let failure = WriteOutcome.missingConfirmation(in: reply) {
                throw DBError.outcomeUnknown("The changes were saved, but the replica set did not confirm it, so a failover could undo them. "
                    + "\(DBError.server(failure.error).localizedDescription).")
            }
        } catch let failure as ServerFailure where Self.leavesCommitUnknown(failure) {
            throw DBError.outcomeUnknown("The server could not confirm that the changes were saved. \(failure.error.message)")
        } catch let failure as ServerFailure where failure.wroteNothing {
            // Open, it would keep the documents locked for a minute.
            await abort()
            throw failure
        }
        return true
    }

    /// The label is up to the client when the server does not send it.
    private static func leavesCommitUnknown(_ failure: ServerFailure) -> Bool {
        // With this one, the server says that the transaction was undone.
        if failure.labels.contains(ServerFailure.Label.transient) { return false }
        if failure.labels.contains(ServerFailure.Label.unknownCommit) { return true }
        // The commit did not start.
        if failure.wroteNothing { return false }
        return failure.isOverload || failure.isAny(of: ServerFailure.Code.halfway.union(ServerFailure.Code.notPrimary))
    }

    func applyInOrder(_ writes: [DocumentChange], _ operation: MongoLink.Operation) async throws {
        for (index, write) in writes.enumerated() {
            // Nothing was written before the first one, so only that one may connect again.
            let step = index == 0 ? MongoLink.Step.first : .next
            let applied = index == 0 ? "" : " This server has no transactions: \(index == 1 ? "the change" : "the \(index) changes") before it "
                + "\(index == 1 ? "was" : "were") already saved."
            let reply: MongoDocument
            do {
                reply = try await operation.call(write.command, database: database, step, .write)
                try check(reply)
            } catch Rejection.noMatch {
                throw DBError.conflict("\(position(index, writes)) did not find its document: it was changed or deleted.\(applied)")
            } catch let failure as ServerFailure where index > 0 {
                var error = failure.error
                error.message = "\(position(index, writes)) failed: \(error.message)\(applied)"
                throw DBError.server(error)
            } catch let error as DBError where index > 0 {
                throw DBError.outcomeUnknown("\(position(index, writes)) was not confirmed: \(error.localizedDescription)\(applied)")
            }
            if let failure = WriteOutcome.missingConfirmation(in: reply) {
                let rest = index + 1 < writes.count ? " The changes after it were not sent." : ""
                throw DBError.outcomeUnknown("\(position(index, writes)) was saved, but the replica set did not confirm it, so a failover could undo it. "
                    + "\(DBError.server(failure.error).localizedDescription).\(applied)\(rest)")
            }
        }
    }

    private enum Rejection: Error { case noMatch }

    /// Every change touches exactly one document (DAT-5).
    private func check(_ reply: MongoDocument) throws {
        try CommandResult.checkWrites(in: reply)
        guard reply["n"]?.integerValue == 1 else { throw Rejection.noMatch }
    }

    private func position(_ index: Int, _ writes: [DocumentChange]) -> String {
        writes.count == 1 ? "The change" : "Change \(index + 1) of \(writes.count)"
    }
}
