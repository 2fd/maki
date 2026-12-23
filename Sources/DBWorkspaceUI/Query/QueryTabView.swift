import DBCore
import DBDesign
import SwiftUI

/// The content of a query tab: the editor, and what its statements returned.
struct QueryTabView: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var query: QueryTabModel

    var body: some View {
        VStack(spacing: 0) {
            QueryBar(query: query)
            Hairline()
            if query.isCut { cutNotice }
            SplitPanes(share: $query.editorShare, label: "Height of the editor") { editor } bottom: { QueryResults(query: query) }
        }
        .background(Palette.surface)
        .sheet(item: Binding { query.confirmation } set: { if $0 == nil { query.cancelConfirmation() } }) { RunConfirmationView(confirmation: $0, confirm: query.confirm, cancel: query.cancelConfirmation) }
        .sheet(item: Binding { query.export } set: { if $0 == nil { query.export = nil } }) { ExportView(export: $0) }
        .failureAlert($query.alert)
    }

    private var editor: some View {
        let settings = workspace.context.services.settings
        return QueryEditor(
            text: $query.text, selection: $query.selection, language: query.language,
            style: EditorStyle(fontName: settings.editorFontName, fontSize: settings.editorFontSize, tabWidth: settings.tabWidth), marker: query.marker,
            completions: { [query, catalog = workspace.catalog] in await QueryCompletions(catalog: catalog, language: query.language, usesCatalog: !query.isInAnotherDatabase).list(in: $0.text, at: $0.cursor) },
            isFocusedOnAppear: true
        ) { command in
            switch command {
            case .run(let fragment): query.run(fragment)
            case .runAll: query.runAll()
            case .cancel: query.stop()
            }
        }
    }

    private var cutNotice: some View {
        VStack(spacing: 0) {
            Label("The history does not keep passwords or very long texts. Complete the statement to run it.", systemImage: "scissors")
                .font(.system(size: 12))
                .foregroundStyle(Palette.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.medium)
                .padding(.vertical, Spacing.small)
                .background(Palette.warning.tint)
            Hairline()
        }
    }
}

/// What can be done with the query, and what is special about the place where it runs.
private struct QueryBar: View {
    let query: QueryTabModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            HStack(spacing: 2) {
                if query.phase == .idle {
                    BarCommand(.run, title: "Run", showsKeys: true, isProminent: true)
                    BarCommand(.runAll, showsKeys: true)
                } else {
                    BarCommand(.stop, title: query.phase == .stopping ? "Stopping…" : nil, showsKeys: true)
                }
            }
            .fixedSize()
            // In a narrow window the symbols are enough: each one explains itself.
            ViewThatFits(in: .horizontal) {
                notes.fixedSize()
                notes.labelStyle(.iconOnly).fixedSize()
            }
            Spacer(minLength: 0)
            CommandButton(.saveChanges).labelStyle(.titleAndIcon).buttonStyle(.bar).fixedSize()
        }
        .paneBar(padding: Spacing.xSmall)
    }

    private var notes: some View {
        HStack(spacing: Spacing.medium) {
            if query.context.connection.safeMode != .off || query.isInAnotherDatabase || query.hasOpenTransaction || query.waitsForSettings { Hairline(axis: .vertical).frame(height: 14) }
            switch query.context.connection.safeMode {
            case .off: EmptyView()
            case .confirmWrites: note("Asks before writes", symbol: "hand.raised", help: "The safe mode of this connection asks before every statement that changes something.")
            case .readOnly: note("Read-only connection", symbol: "lock", help: SafeMode.readOnlyExplanation(for: query.context.connection.engine, guarantee: query.link.guarantee ?? query.context.link.guarantee))
            }
            if query.isInAnotherDatabase, let database = query.database {
                Button { query.useDatabaseOfWindow() } label: {
                    note("Runs in \(query.context.connection.engine.databaseTitle(database))", symbol: "cylinder", help: "This tab uses another database than the window. Click to use the one of the window.", color: Palette.warning)
                }
                .buttonStyle(.plain)
            }
            if query.hasOpenTransaction {
                note("Transaction open", symbol: "arrow.triangle.branch", help: "Others do not see your changes until you run COMMIT. ROLLBACK discards them.", color: Palette.warning)
            }
            if query.waitsForSettings {
                note("Old settings", symbol: "clock.arrow.circlepath", help: "The connection was edited. This tab goes on in its old session, and takes the new settings when its work ends.", color: Palette.warning)
            }
        }
    }

    private func note(_ text: String, symbol: String, help: String, color: ThemeColor = Palette.textSecondary) -> some View {
        Label(text.shortened(to: 40), systemImage: symbol)
            .labelIconToTitleSpacing(5)
            .font(.system(size: 11))
            .foregroundStyle(color)
            .lineLimit(1)
            .help(help)
            .accessibilityHint(help)
    }
}

/// A command in a bar with its name and its keys.
private struct BarCommand: View {
    @Environment(WorkspaceModel.self) private var workspace
    private let command: WorkspaceCommand
    private let title: String
    private let showsKeys: Bool
    private let isProminent: Bool

    init(_ command: WorkspaceCommand, title: String? = nil, showsKeys: Bool = false, isProminent: Bool = false) {
        self.command = command
        self.title = title ?? command.title
        self.showsKeys = showsKeys
        self.isProminent = isProminent
    }

    var body: some View {
        let isEnabled = workspace.canPerform(command)
        Button { workspace.perform(command) } label: {
            HStack(spacing: 5) {
                Image(systemName: command.symbol).font(.system(size: 10)).foregroundStyle(isProminent && isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.foreground))
                Text(title).fontWeight(isProminent ? .medium : .regular)
                if showsKeys { Text(command.keys).font(.system(size: 11)).foregroundStyle(Palette.textSecondary) }
            }
        }
        .buttonStyle(.bar)
        .disabled(!isEnabled)
        .help(command.tooltip())
        .accessibilityLabel(title)
    }
}
