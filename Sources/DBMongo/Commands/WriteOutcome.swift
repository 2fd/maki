import DBCore
import DBLanguage

/// What a reply says when a write did not end as it should.
/// https://www.mongodb.com/docs/manual/reference/command/update/#output
enum WriteOutcome {
    /// The error that ended a write halfway, if any. A router answers `ok: 1` and puts what happened in a shard in
    /// `writeErrors`, and so does a primary that steps down.
    static func interruption(in reply: MongoDocument) -> ServerFailure? {
        let failure: ServerFailure?
        if ServerFailure.isFailure(reply) {
            let whole = ServerFailure(details: reply)
            // Without another label, having too much work does not say that the command did not start.
            failure = whole.isAny(of: ServerFailure.Code.halfway) || whole.isOverload && !whole.wroteNothing ? whole : nil
        } else {
            let codes = ServerFailure.Code.halfway.union(ServerFailure.Code.notPrimary)
            failure = writeErrors(in: reply).first { code(of: $0, isIn: codes) }.map { ServerFailure(details: $0, in: reply) }
        }
        // The label is only good when the numbers agree with it.
        guard let failure, !failure.wroteNothing || changed(in: reply) != 0 else { return nil }
        return failure
    }

    /// Outside a transaction, nothing undoes what was written before the interruption.
    /// - Parameter mayGoOn: The write was stopped in a router, which does not stop it in the shards:
    ///   https://www.mongodb.com/docs/manual/reference/command/killOp/
    static func unknown(because failure: ServerFailure, in reply: MongoDocument, mayGoOn: Bool = false) -> DBError {
        let count = changed(in: reply)
        // A minimum: the server leaves out what the interrupted part had changed.
        let effect = switch count {
        case ...0: "What it had already changed stays changed."
        case 1: "At least 1 document was changed, and it stays changed."
        default: "At least \(count) documents were changed, and they stay changed."
        }
        return .outcomeUnknown("The write stopped before its end: \(DBError.server(failure.error).localizedDescription). \(effect)"
            + (mayGoOn ? " The shards of the cluster may still be working on it." : ""))
    }

    /// Why the replica set did not confirm a write that was done, if it did not. A new primary may not have it.
    static func missingConfirmation(in reply: MongoDocument) -> ServerFailure? {
        reply["writeConcernError"]?.documentValue.map { ServerFailure(details: $0) }
    }

    /// The server stopped being the primary, even if the reply has no error of its own.
    static func tellsThatThePrimaryMoved(_ reply: MongoDocument) -> Bool {
        let errors = (ServerFailure.isFailure(reply) ? [reply] : []) + [reply["writeConcernError"]?.documentValue].compactMap(\.self) + writeErrors(in: reply)
        return errors.contains { code(of: $0, isIn: ServerFailure.Code.primaryMoved) }
    }

    private static func writeErrors(in reply: MongoDocument) -> [MongoDocument] {
        (reply["writeErrors"]?.arrayValue ?? []).compactMap(\.documentValue)
    }

    private static func code(of details: MongoDocument, isIn codes: Set<Int64>) -> Bool {
        details["code"]?.integerValue.map(codes.contains) ?? false
    }

    private static func changed(in reply: MongoDocument) -> Int64 {
        // `n` also counts the documents that already had the new values.
        guard let modified = reply["nModified"]?.integerValue else { return reply["n"]?.integerValue ?? 0 }
        return modified &+ Int64(reply["upserted"]?.arrayValue?.count ?? 0)
    }
}
