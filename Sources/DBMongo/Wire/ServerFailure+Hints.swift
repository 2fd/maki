import DBCore

/// What the app knows about an error and the server does not say.
extension ServerFailure {
    static func hint(_ code: Int64?, _ message: String, isOverload: Bool, wroteNothing: Bool) -> String? {
        let nothing = wroteNothing ? "Nothing was written." : nil
        let sentences: [String?] = if isOverload {
            ["The server has too much work.", nothing, "Try again in a moment."]
        } else if code.map(Code.primaryMoved.contains) == true {
            ["This server is not the primary of its replica set.", nothing]
        } else if code == Code.needsLoadBalanced {
            ["This server is behind a load balancer. Add loadBalanced=true to the connection."]
        } else {
            [nothing, sharedClusterLimit(message.lowercased())]
        }
        let hint = sentences.compactMap(\.self).joined(separator: " ")
        return hint.isEmpty ? nil : hint
    }

    /// The limits of the clusters Free and Flex of Atlas (ATL-4). The code is the same for all of them, and also for other clusters, so only
    /// the text says what happened: https://www.mongodb.com/docs/atlas/reference/free-shared-limitations/
    private static func sharedClusterLimit(_ message: String) -> String? {
        if message.contains("is not allowed in this atlas tier") {
            return "Atlas Free and Flex clusters do not run this command, and do not let anybody use the databases admin, local and config. A dedicated cluster does."
        }
        // The server does not tell one from the other.
        if message.contains("is not allowed or the syntax is incorrect") {
            return "Either it is badly written, or it is one of the commands and stages that Atlas Free and Flex clusters do not have, such as $where, "
                + "$currentOp and $function. A dedicated cluster has them."
        }
        if message.contains("space quota") {
            return "The cluster is full: its tier has a limit of storage. Delete documents or indexes that nobody needs, or move it to a larger tier."
        }
        return nil
    }
}
