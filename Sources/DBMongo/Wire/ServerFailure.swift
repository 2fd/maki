import DBCore
import DBLanguage

/// An error that the server answered. The connection is still in order.
struct ServerFailure: Error {
    let code: Int64?
    let error: ServerError
    let labels: Set<String>

    /// Codes and their categories from https://github.com/mongodb/mongo/blob/v7.0/src/mongo/base/error_codes.yml
    enum Code {
        static let maxTimeExpired: Int64 = 50
        static let duplicateKey: Int64 = 11000
        static let namespaceNotFound: Int64 = 26
        static let namespaceExists: Int64 = 48
        static let documentValidation: Int64 = 121
        /// CannotInsertTimeseriesBucketsWithMixedSchema.
        static let mixedSchema: Int64 = 408
        /// SnapshotTooOld, SnapshotUnavailable.
        static let snapshotGone: Set<Int64> = [239, 246]
        /// FailedToParse, InvalidOptions, a field of a command that the server does not know, and the same in DocumentDB.
        static let unknownOption: Set<Int64> = [9, 72, 40415, 303]
        /// Atlas answers with this code in the name of its proxies, whatever happened.
        static let atlas: Int64 = 8000
        /// Unauthorized. The small Atlas clusters use their own code.
        static let unauthorized: Set<Int64> = [13, atlas]
        /// NotWritablePrimary, NotPrimaryNoSecondaryOk, NotPrimaryOrSecondary. As the answer to a command, it did not start.
        static let notPrimary: Set<Int64> = [10107, 13435, 13436]
        /// PrimarySteppedDown, InterruptedDueToReplStateChange, ShutdownInProgress, InterruptedAtShutdown.
        static let primaryMoved: Set<Int64> = notPrimary.union([189, 11602, 91, 11600])
        /// What ends a command halfway: PrimarySteppedDown and the categories Interruption, ShutdownError, NetworkError and
        /// NetworkTimeoutError. A router answers with the last two when it loses a shard.
        static let halfway: Set<Int64> = [189, 24, 50, 237, 262, 279, 281, 282, 290, 355, 11600, 11601, 11602, 46841, 91, 333, 6, 7, 89, 202, 317, 384, 9001]
        /// SearchNotEnabled, CommandNotFound, CommandNotSupported, unknown stage of a pipeline.
        static let noSearch: Set<Int64> = [31082, 59, 115, 40324]
        /// IllegalOperation, CommandNotFound, NotImplemented, OperationNotSupportedInTransaction, unknown field.
        static let noTransactions: Set<Int64> = [20, 59, 238, 263, 40415]
    }

    private static let messageLimit = 4000

    static func isFailure(_ reply: MongoDocument) -> Bool {
        let status = reply["ok"]
        return status != .bool(true) && status?.integerValue != 1
    }

    /// `nil` when the command succeeded.
    init?(reply: MongoDocument) {
        guard Self.isFailure(reply) else { return nil }
        self.init(details: reply)
    }

    /// - Parameter details: The reply, an entry of `writeErrors`, or `writeConcernError`.
    init(details: MongoDocument, detail: String? = nil) {
        code = details["code"]?.integerValue
        labels = Set((details["errorLabels"]?.arrayValue ?? []).compactMap(\.stringValue))
        let message = details["errmsg"]?.stringValue ?? "The server reported an error without a message."
        let name = details["codeName"]?.stringValue ?? (code == Code.duplicateKey ? "DuplicateKey" : code.map(String.init))
        let information = details["errInfo"].map { String($0.extendedJSON().prefix(Self.messageLimit)) }
        error = ServerError(message: String(message.prefix(Self.messageLimit)), code: name, detail: detail ?? information,
                            hint: code.map(Code.primaryMoved.contains) == true ? "This server is not the primary of its replica set." : nil)
    }

    func isAny(of codes: Set<Int64>) -> Bool { code.map(codes.contains) ?? false }

    var dbError: DBError {
        code == Code.maxTimeExpired ? .timeout("The query exceeded its time limit and the server stopped it.") : .server(error)
    }
}
