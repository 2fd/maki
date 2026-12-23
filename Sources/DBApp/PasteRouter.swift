import AppKit
import DBConnectionsUI
import DBCore

/// Decides if a paste is meant to fill in the connection form (CON-1), with the rules that ⌘V has in that window and its form.
@MainActor
struct PasteRouter {
    let connections: ConnectionsModel
    /// The window that takes the keys, and where it stands.
    let keyWindow: @MainActor () -> (window: NSWindow, isForm: Bool)?
    var clipboard: @MainActor () -> String? = { NSPasteboard.general.string(forType: .string) }

    var canRoute: Bool { connectionString() != nil }

    /// False leaves the paste to the window.
    func route() -> Bool {
        guard let text = connectionString() else { return false }
        connections.newConnection(from: text)
        return true
    }

    private func connectionString() -> String? {
        guard let (window, isForm) = keyWindow(), let text = clipboard() else { return nil }
        let isEditingText = window.firstResponder is NSText
        let looksLikeURL = text.contains("://")
        // In the form, "host=… password=…" may be meant for the field where the user is.
        let isSuitable = ConnectionStringParser.canParse(text) ? !isForm || looksLikeURL || !isEditingText : !isForm && looksLikeURL && !isEditingText
        return isSuitable ? text : nil
    }
}
