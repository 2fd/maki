import DBCore
import Foundation

/// An error in the words that a panel shows: what happened, and the technical part apart.
struct Failure: Sendable, Hashable, Error {
    var message: String
    /// Detail and hint of the server.
    var detail: String?
    /// Nobody knows whether the server did it (ENG-4).
    var isOutcomeUnknown = false
    /// The server or the encryption refused the settings of the connection, so the same again fails again.
    var isAboutLogin = false
    /// Somebody else is writing in the file or the database, so the same can work in a moment (LITE-3).
    var isBusy = false
    /// It reads more than the connection allows, and its settings can change that (BQ-3).
    var isOverLimit = false

    init(_ message: String, detail: String? = nil, isOutcomeUnknown: Bool = false) {
        self.message = message
        self.detail = detail
        self.isOutcomeUnknown = isOutcomeUnknown
    }

    /// For an alert: what could not be done, and then why.
    init(_ title: String, because error: any Error) {
        let reason = Failure(error)
        self.init(title, detail: [reason.message, reason.detail].compactMap(\.self).joined(separator: "\n"))
    }

    /// For a filter that could not be read: the place of the mistake, in the words of who wrote it.
    init(_ error: any Error, in filter: RowFilter) {
        self.init(error)
        guard case .raw(let text) = filter, case DBError.syntax(_, let position?) = error else { return }
        let units = Array(text.utf16), start = min(max(position, 0), units.count)
        let rest = String(decoding: units[start...].prefix(24), as: UTF16.self)
        detail = rest.isEmpty ? "At the end of the filter." : "At “\(rest)\(start + 24 < units.count ? "…" : "")”."
    }

    init(_ error: any Error) {
        switch error {
        case let failure as Failure: self = failure
        case DBError.server(let server) where ["SQLITE_BUSY", "SQLITE_LOCKED"].contains(server.code):
            // Its code says nothing to people.
            self.init(server.message)
            isBusy = true
        case DBError.server(let server):
            let detail = [server.detail, server.hint.map { "Hint: \($0)" }].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n")
            self.init(DBError.server(server).localizedDescription, detail: detail.isEmpty ? nil : detail)
        case DBError.outcomeUnknown(let message):
            self.init(message)
            isOutcomeUnknown = true
        case DBError.authentication(let message), DBError.tls(let message):
            self.init(message)
            isAboutLogin = true
        default: self.init(error.localizedDescription)
        }
    }
}
