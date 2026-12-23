import AppKit
import SwiftUI

/// The menus of a workspace window (WIN-8). Add it to the `.commands` of the app; it follows the window in front.
public struct WorkspaceMenus: Commands {
    @FocusedValue(\.workspace) private var front
    private let isDisabled: Bool

    /// - Parameter isDisabled: turns every command off and leaves the names of the tabs out, for a locked app (LOCK-3).
    public init(isDisabled: Bool = false) { self.isDisabled = isDisabled }

    private var workspace: WorkspaceModel? { isDisabled ? nil : front }

    public var body: some Commands {
        CommandGroup(replacing: .saveItem) { FileItems(workspace: workspace, isDisabled: isDisabled) }
        CommandGroup(after: .pasteboard) {
            Menu("Copy rows as") { ForEach(CopyFormat.allCases, id: \.self) { CommandMenuButton(.copy($0), title: $0.title, workspace: workspace) } }
            Divider()
            item(.addRow)
            item(.edit)
            item(.duplicateRows)
            item(.deleteRows)
            item(.restoreRows)
            if workspace?.connection.engine.isKeyValue == true {
                Divider()
                item(.renameKey)
                item(.setExpiration)
                item(.deleteKey)
            }
        }
        CommandGroup(before: .toolbar) {
            item(.showData)
            item(.showStructure)
            if workspace?.connection.engine == .mongodb { item(.showDocuments) }
            if workspace?.connection.engine == .memcached { item(.showStatistics) }
            Divider()
            item(.toggleFilters)
            item(.filterByValue)
            item(.toggleInspector)
            Divider()
            item(.firstPage)
            item(.previousPage)
            item(.nextPage)
            item(.lastPage)
            if workspace?.context.chargesForReading == true { item(.countRows) }
            Divider()
            item(.refresh)
            item(.reconnect)
            Divider()
        }
        CommandMenu("Query") {
            item(.run)
            item(.runAll)
            item(.stop)
            Divider()
            item(.previousResult)
            item(.nextResult)
        }
        CommandGroup(before: .windowList) {
            item(.previousTab)
            item(.nextTab)
            TabItems(workspace: workspace)
            Divider()
        }
    }

    private func item(_ command: WorkspaceCommand) -> some View { CommandMenuButton(command, workspace: workspace) }
}

/// The File menu. Dumps and restores are here, next to the export, where macOS has what imports and exports.
struct FileItems: View {
    let workspace: WorkspaceModel?
    let isDisabled: Bool

    var body: some View {
        item(.newQuery)
        item(.reopenQuery)
        item(.openQuickly)
        item(.switchDatabase)
        Divider()
        item(.saveChanges)
        item(.saveQueryAs)
        item(.discardChanges)
        Divider()
        item(.export)
        item(.dump)
        item(.restore)
        Divider()
        CloseButtons(workspace: workspace).disabled(isDisabled)
    }

    private func item(_ command: WorkspaceCommand) -> some View { CommandMenuButton(command, workspace: workspace) }
}

/// A view of its own, so that the menu follows the changes of the workspace.
struct CommandMenuButton: View {
    private let command: WorkspaceCommand
    private let title: String?
    private let workspace: WorkspaceModel?

    init(_ command: WorkspaceCommand, title: String? = nil, workspace: WorkspaceModel?) {
        self.command = command
        self.title = title
        self.workspace = workspace
    }

    var body: some View {
        Button(title ?? workspace?.title(of: command) ?? command.title, systemImage: command.symbol) { workspace?.perform(command) }
            .keyboardShortcut(command.shortcut)
            .disabled(workspace?.canPerform(command) != true)
    }
}

/// ⌘W closes a tab while there is one, and the window otherwise, as in Safari.
private struct CloseButtons: View {
    let workspace: WorkspaceModel?

    var body: some View {
        if let workspace, workspace.canPerform(.closeTab) {
            CommandMenuButton(.closeTab, workspace: workspace)
            Button("Close window") { closeWindow() }.keyboardShortcut("w", modifiers: [.command, .shift])
        } else {
            Button("Close window") { closeWindow() }.keyboardShortcut("w")
        }
    }

    private func closeWindow() { NSApp.keyWindow?.performClose(nil) }
}

private struct TabItems: View {
    let workspace: WorkspaceModel?

    var body: some View {
        if let workspace, !workspace.tabs.isEmpty {
            Divider()
            ForEach(Array(workspace.tabs.prefix(9).enumerated()), id: \.element.id) { index, tab in
                CommandMenuButton(.selectTab(index), title: tab.model.title, workspace: workspace)
            }
        }
    }
}
