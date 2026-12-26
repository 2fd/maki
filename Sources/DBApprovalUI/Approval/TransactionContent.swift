import DBDesign
import DBPolicy

/// Whether a statement runs in a transaction, in words for the user (TX-3): green if it does, and red if it does not.
struct TransactionContent: Sendable, Hashable {
    let title: String
    let tone: Tone
    let symbol: String
    let explanation: String
    let inTheLog: String

    init(_ use: TransactionUse) {
        switch use {
        case .inside:
            (title, tone, symbol) = ("In a transaction", .success, "checkmark.circle")
            explanation = "Everything is saved at the end, or nothing is."
            inTheLog = "Yes"
        case .declined:
            (title, tone, symbol) = ("No transaction", .danger, "exclamationmark.octagon")
            explanation = "The requester asked for it. Each statement is saved when it ends, and a failure doesn’t undo what ran before."
            inTheLog = "No, as the requester asked"
        case .unavailable:
            (title, tone, symbol) = ("No transaction", .danger, "exclamationmark.octagon")
            explanation = "This service has no transactions. What it does can’t be undone."
            inTheLog = "No, the service has none"
        }
    }
}
