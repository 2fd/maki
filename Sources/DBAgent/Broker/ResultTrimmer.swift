import DBCore

/// Cuts results to the limits of a reply and says what is missing (SEC-4).
enum ResultTrimmer {
    /// For the message around the results, the notes included.
    private static let envelope = 4 * 1024
    private static let maximumNotices = 20
    private static let maximumNoticeLength = 1_000

    static func trim(_ results: [ResultSet], rowLimit: Int, byteLimit: Int) -> AgentResult {
        var reply = AgentResult(results: [])
        var available = byteLimit - envelope
        for (index, result) in results.enumerated() {
            var kept = result
            kept.notices = shortNotices(result.notices)
            kept.commandTag = result.commandTag.map { UntrustedText.singleLine($0, limit: maximumNoticeLength) }
            kept.rows = []
            kept.documents = result.documents.map { _ in [] }
            available -= WireSize.ofHeader(kept)
            guard available >= 0 else {
                reply.notes.append("\(results.count - index) of \(results.count) results were left out, because the reply reached its size limit.")
                break
            }

            var isFull = false
            for (number, row) in result.rows.prefix(rowLimit).enumerated() {
                let document = result.documents.flatMap { number < $0.count ? $0[number] : nil }
                let size = WireSize.of(row, document: document)
                guard size <= available else {
                    isFull = true
                    break
                }
                available -= size
                kept.rows.append(row)
                if let document { kept.documents?.append(document) }
            }

            kept.isTruncated = result.isTruncated || kept.rows.count < result.rows.count
            if kept.isTruncated {
                let source = results.count > 1 ? "Result \(index + 1) has" : "The result has"
                let cause = if isFull {
                    "the reply reached its size limit. Select fewer rows or columns"
                } else if kept.rows.count >= rowLimit {
                    "of the row limit"
                } else {
                    // A driver reads as much as fits in the memory that it has for a result.
                    "the whole result is too large to read. Select fewer rows or columns"
                }
                reply.notes.append("\(source) more rows. Only the first \(kept.rows.count) are included, because \(cause).")
            }
            reply.results.append(kept)
        }
        return reply
    }

    static func shortNotices(_ notices: [String]) -> [String] {
        let shown = notices.prefix(maximumNotices).map { UntrustedText.singleLine($0, limit: maximumNoticeLength) }
        return notices.count > maximumNotices ? shown + ["\(notices.count - maximumNotices) more notices were left out."] : shown
    }
}
