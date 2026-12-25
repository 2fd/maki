import DBCore
import DBDesign
import SwiftUI

/// The content of a table tab: its rows or its structure.
struct TableTabView: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var table: TableTabModel

    var body: some View {
        VStack(spacing: 0) {
            TableBar(table: table)
            Hairline()
            switch table.face {
            case .data, .documents:
                if table.isFilterBarVisible {
                    FilterBar(table: table)
                    Hairline()
                }
                TableRows(table: table)
            case .structure:
                StructureView(table: table)
            }
        }
        .background(Palette.surface)
        .sheet(item: Binding { table.review } set: { if $0 == nil { table.cancelReview() } }) { SaveReviewView(review: $0, table: table) }
        .sheet(item: Binding { table.export } set: { if $0 == nil { table.export = nil } }) { ExportView(export: $0) }
        .sheet(item: Binding { table.documentEditor } set: { if $0 == nil { table.documentEditor?.cancel() } }) { DocumentEditorView(editor: $0, name: table.title) }
        .failureAlert($table.alert)
        .confirmationDialog("Count the \(table.rowNoun.plural)?", isPresented: Binding { table.countOffer != nil } set: { if !$0 { table.countOffer = nil } }, presenting: table.countOffer) { _ in
            Button("Count \(table.rowNoun.plural)", action: table.countRows)
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }
}

/// Data or structure, and what can be done with the rows.
private struct TableBar: View {
    @Bindable var table: TableTabModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            Picker("View", selection: $table.face) {
                Text(table.holdsDocuments ? "Grid" : "Data").tag(TableTabModel.Face.data)
                if table.holdsDocuments { Text("JSON").tag(TableTabModel.Face.documents) }
                Text("Structure").tag(TableTabModel.Face.structure)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            if let blocker = table.editBlocker, table.face != .structure {
                Label(blocker.title, systemImage: "lock")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .help(blocker.explanation)
                    .accessibilityHint(blocker.explanation)
            } else if let missing = table.missingPrivileges, table.face != .structure {
                Label(missing, systemImage: "lock.open.trianglebadge.exclamationmark")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .help("The server does not let this user do it.")
                    .accessibilityHint("The server does not let this user do it.")
            }
            Spacer(minLength: 0)
            if table.face != .structure {
                HStack(spacing: 2) {
                    if table.isEditable {
                        CommandButton(.addRow)
                        if table.holdsDocuments { CommandButton(.edit) }
                        CommandButton(.duplicateRows)
                        if table.canPerform(.restoreRows), !table.canPerform(.deleteRows) { CommandButton(.restoreRows) } else { CommandButton(.deleteRows) }
                        Hairline(axis: .vertical).frame(height: 14).padding(.horizontal, Spacing.xSmall)
                    }
                    CommandButton(.export)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bar)
            }
        }
        .paneBar()
    }
}

/// The grid, or why there is none.
private struct TableRows: View {
    @Environment(WorkspaceModel.self) private var workspace
    let table: TableTabModel

    var body: some View {
        if table.page != nil {
            VStack(spacing: 0) {
                if let offer = table.rowsOffer {
                    OfferBanner(offer: offer, run: table.retry, dismiss: table.dismissFailure)
                    Hairline()
                } else if let failure = table.failure {
                    let retry: (() -> Void)? = failure.isAboutFilter ? nil : { table.retry() }
                    FailureBanner(title: failure.isAboutFilter ? "Could not apply the filter" : "Could not load the \(table.rowNoun.plural)", failure: failure.reason, retry: retry, dismiss: table.dismissFailure)
                    Hairline()
                }
                rows
                    .opacity(table.isLoading ? 0.45 : 1)
                    // A fast answer should not make the rows blink.
                    .animation(table.isLoading ? .easeIn(duration: 0.15).delay(0.3) : nil, value: table.isLoading)
                    .overlay { if table.content.rows.isEmpty { emptyState.background(Palette.surface).padding(.top, table.face == .data ? Metrics.barHeight : 0) } }
                if let notices = table.page?.result.notices, !notices.isEmpty {
                    Hairline()
                    Notices(notices: notices)
                }
            }
        } else if let offer = table.rowsOffer {
            EmptyState("These rows cost money", message: offer.message, symbol: "creditcard", actionTitle: "Run the query", action: table.retry)
        } else if let failure = table.failure {
            ErrorState("Could not load the \(table.rowNoun.plural)", message: failure.reason.message, detail: failure.reason.detail, retry: table.retry)
        } else if table.waitsForConsent, !table.isLoading {
            EmptyState("The rows are not loaded", message: "This \(table.object.kind.noun) needs a query, and \(table.context.connection.serviceKind.displayName) charges for what a query reads.", symbol: table.symbol, actionTitle: "Load rows",
                       action: table.loadRows)
        } else {
            Delayed { LoadingState("Loading \(table.rowNoun.plural)…") { workspace.perform(.stop) } }
        }
    }

    @ViewBuilder private var rows: some View {
        @Bindable var table = table
        let selection = Binding { table.selection } set: { table.select($0) }
        if table.face == .documents {
            DocumentList(documents: table.shownDocuments, status: table.content.rowStatus, firstNumber: table.content.firstRowNumber, selection: selection, commands: Self.commands)
        } else {
            DataGrid("\(table.rowNoun.plural.sentenceCased) of \(table.title)", content: table.content, selection: selection, sort: table.request.sort, layout: $table.layout, actions: actions)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if table.request.offset > 0 {
            EmptyState("No \(table.rowNoun.plural) on this page", symbol: "tablecells", actionTitle: "Go to the first page") { workspace.perform(.firstPage) }
        } else if table.request.filter != .none {
            EmptyState("No matching \(table.rowNoun.plural)", message: "The filter leaves out everything.", symbol: "line.3.horizontal.decrease", actionTitle: "Clear filter", action: table.clearFilter)
        } else if table.canPerform(.addRow) {
            EmptyState("No \(table.rowNoun.plural)", message: "This \(table.object.kind.noun) is empty.", symbol: table.symbol, actionTitle: workspace.title(of: .addRow)) { workspace.perform(.addRow) }
        } else {
            EmptyState("No \(table.rowNoun.plural)", message: "This \(table.object.kind.noun) is empty.", symbol: table.symbol)
        }
    }

    private var actions: GridActions {
        var actions = GridActions(sort: { table.sort(by: $0) }, menu: { _ in workspace.rowMenu(Self.commands) })
        if table.canEditCells { actions.commit = { try table.commit($1, to: $0) } }
        if table.isEditable { actions.deleteRows = { table.deleteRows($0) } }
        return actions
    }

    private static let commands: [WorkspaceCommand] = [.edit, .filterByValue, .duplicateRows, .deleteRows, .restoreRows]
}

/// A filter or an order that costs money. The rows on screen are the ones from before.
private struct OfferBanner: View {
    let offer: CostOffer
    let run: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: "creditcard").foregroundStyle(Palette.warning).accessibilityHidden(true)
            Text(offer.message).textSelection(.enabled).lineLimit(6).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Spacing.small)
            Button("Run the query", action: run).controlSize(.small)
            Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.bar).help("Keep the rows from before")
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.text)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .background(Palette.warning.tint)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
    }
}
