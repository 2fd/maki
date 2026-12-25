import AppKit
import DBCore
import DBStore
import UniformTypeIdentifiers

/// What a workspace needs from the app.
public struct WorkspaceServices {
    let provider: any SessionProviding
    let settings: AppSettings
    let history: HistoryStore
    let savedQueries: SavedQueriesStore
    let drafts: DraftStore
    let schemas: SchemaCache?
    let clipboard: any Clipboard
    let saveLocation: any SaveLocationChooser
    let transfers: TransferServices?
    let editConnection: (@MainActor (ConnectionConfig.ID) -> Void)?
    let limitAgents: (@MainActor (ConnectionConfig) -> Void)?

    /// The stores have no default: tests and previews must not touch the files of the user.
    /// - Parameters:
    ///   - schemas: what to show while a window connects. Without it, the window waits for the server.
    ///   - transfers: for dumps and restores. Without them, the window does not offer them.
    ///   - editConnection: opens the settings of a connection, when it fails. Without it, the window does not offer it.
    ///   - limitAgents: takes the writes away from the agents of a connection whose user can only read. Without it, they stay as they are.
    public init(provider: any SessionProviding, settings: AppSettings, history: HistoryStore, savedQueries: SavedQueriesStore, drafts: DraftStore, schemas: SchemaCache? = nil, clipboard: any Clipboard = SystemClipboard(),
                saveLocation: any SaveLocationChooser = SavePanel(), transfers: TransferServices? = nil,
                editConnection: (@MainActor (ConnectionConfig.ID) -> Void)? = nil, limitAgents: (@MainActor (ConnectionConfig) -> Void)? = nil) {
        self.provider = provider
        self.settings = settings
        self.history = history
        self.savedQueries = savedQueries
        self.drafts = drafts
        self.schemas = schemas
        self.clipboard = clipboard
        self.saveLocation = saveLocation
        self.transfers = transfers
        self.editConnection = editConnection
        self.limitAgents = limitAgents
    }
}

@MainActor
public protocol Clipboard {
    func copy(_ text: String)
}

public struct SystemClipboard: Clipboard {
    public nonisolated init() {}

    public func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Asks the user where to save a file.
@MainActor
public protocol SaveLocationChooser {
    /// `nil` when the user cancels.
    func chooseLocation(suggestedName: String, type: UTType) async -> URL?
}

public struct SavePanel: SaveLocationChooser {
    public nonisolated init() {}

    public func chooseLocation(suggestedName: String, type: UTType) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        return await panel.begin() == .OK ? panel.url : nil
    }
}
