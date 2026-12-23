import AppKit
import DBCore
import System

/// What dumps and restores need from the app (DMP-*).
public struct TransferServices {
    let dumps: any DumpProviding
    let copies: any RestoreCopying
    let files: any RestoreFileChooser
    let reveal: @MainActor (URL) -> Void
    let close: @Sendable (FileDescriptor) -> Void

    /// - Parameters:
    ///   - reveal: shows a file in the Finder.
    ///   - close: lets go of a file that the user chose to restore. It can be a database that a session of this app has open, and closing it would take
    ///     away the locks of SQLite: then the app has to keep it until that session ends.
    public init(dumps: any DumpProviding, copies: any RestoreCopying, files: any RestoreFileChooser = OpenPanel(),
                reveal: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
                close: @escaping @Sendable (FileDescriptor) -> Void = { try? $0.close() }) {
        self.dumps = dumps
        self.copies = copies
        self.files = files
        self.reveal = reveal
        self.close = close
    }
}

/// Takes a copy of a file that nobody else can change, so that what the user sees is what is restored (DMP-6).
public protocol RestoreCopying: Sendable {
    associatedtype Copy: RestoreCopy
    /// The file is a regular one, or this throws. Cancelling the task stops it.
    func copy(_ file: FileDescriptor) async throws -> Copy
}

/// It goes away with its last reference.
public protocol RestoreCopy: AnyObject, Sendable {
    /// Valid only while this object is.
    var file: FileDescriptor { get }
    var size: Int64 { get }
}

/// Asks the user which file to restore.
@MainActor
public protocol RestoreFileChooser {
    /// `nil` when the user cancels.
    /// - Parameter window: the one that will get what the file has. `nil` when it is not on the screen.
    func chooseFile(for window: NSWindow?) async -> URL?
}

public struct OpenPanel: RestoreFileChooser {
    public nonisolated init() {}

    public func chooseFile(for window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        // Every kind of file: other tools give their dumps any name, and the file itself says what it is.
        panel.message = "Choose the dump to restore. Nothing runs until you confirm it."
        panel.prompt = "Open dump"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard let window else { return await panel.begin() == .OK ? panel.url : nil }
        // As a sheet: it shows where the restore goes, and nothing else can be opened in the window meanwhile.
        let answer = await panel.beginSheetModal(for: window)
        // The sheet of the restore takes its place, and AppKit may still have this one there.
        panel.orderOut(nil)
        return answer == .OK ? panel.url : nil
    }
}
