import DBCore
import DBDesign
import SwiftUI

/// What the last run returned, with one tab for each statement (QRY-3).
struct QueryResults: View {
    @Environment(WorkspaceModel.self) private var workspace
    let query: QueryTabModel

    var body: some View {
        VStack(spacing: 0) {
            if let refusal = query.refusal {
                FailureBanner(title: "Nothing was run", failure: refusal, retryTitle: "Edit connection…", retry: refusal.isOverLimit ? workspace.editConnection : nil, dismiss: query.dismissRefusal)
                Hairline()
            }
            if query.results.count > 1 { ResultTabs(query: query) }
            if let result = query.selectedResult {
                StatementResultView(query: query, result: result).id(result.id)
            } else {
                EmptyState("No results yet", message: "\(WorkspaceCommand.run.keys) runs the statement under the cursor.", symbol: "play")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Results")
    }
}

/// The statements of the run, in order.
private struct ResultTabs: View {
    let query: QueryTabModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                // A script can have thousands of statements.
                LazyHStack(spacing: 0) {
                    ForEach(query.results) { result in
                        ResultTab(result: result, isSelected: result.id == query.selectedResultID) { query.selectedResultID = result.id }
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: query.selectedResultID, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .frame(height: Metrics.barHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceBar)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Statements")
    }
}

private struct ResultTab: View {
    let result: StatementResult
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: select) {
            HStack(spacing: 6) {
                if result.isRunning {
                    ProgressView().controlSize(.mini).frame(width: 12)
                } else {
                    Image(systemName: result.outcome.symbol).font(.system(size: 10, weight: .medium)).foregroundStyle(result.outcome.tone.color).frame(width: 12)
                }
                Text(result.title).font(.system(size: 11.5, weight: isSelected ? .medium : .regular)).lineLimit(1).truncationMode(.tail).foregroundStyle(isSelected ? Palette.text : Palette.textSecondary)
                if let count = result.countText { Text(count).font(.system(size: 11).monospacedDigit()).foregroundStyle(Palette.textSecondary).fixedSize() }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: 220, maxHeight: .infinity)
            .background(isSelected ? Palette.surface.color : isHovered ? Palette.outline.color.opacity(0.1) : .clear)
            .overlay(alignment: .trailing) { Hairline(axis: .vertical) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(result.statement.text.shortened(to: 300))
        .accessibilityLabel(result.title)
        .accessibilityValue([result.outcome.name, result.summary].compactMap(\.self).joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The rows of a statement, or what happened instead.
struct StatementResultView: View {
    @Environment(WorkspaceModel.self) private var workspace
    let query: QueryTabModel
    @Bindable var result: StatementResult

    var body: some View {
        switch result.outcome {
        case .waiting: EmptyState("Waiting", message: "It runs after the statements before it.", symbol: "clock")
        case .running: Delayed { LoadingState(query.phase == .stopping ? "Stopping…" : "Running…") }
        case .stopped: EmptyState("Stopped", message: "You stopped this statement.", symbol: "stop.circle")
        case .skipped: EmptyState("Not run", message: "The run ended before this statement.", symbol: "forward.end")
        case .failed(let failure): error(failure)
        case .finished where result.hasRows: rows
        case .finished: message
        }
    }

    private func error(_ failure: Failure) -> some View {
        // Only when nothing else would run again with it.
        let busyTitle = query.context.connection.busyTitle
        if failure.isBusy, query.results.count == 1 { return ErrorState(busyTitle, message: failure.message, retryTitle: "Try again", retry: query.tryAgain) }
        let title = result.failedLine.map { "Error in line \($0.formatted())" } ?? (failure.isOutcomeUnknown ? "The result is unknown" : failure.isBusy ? busyTitle : "The statement failed")
        let retry: (() -> Void)? = query.marker == nil ? nil : { query.revealError() }
        return ErrorState(title, message: failure.message, detail: failure.detail, retryTitle: "Show in the editor", retry: retry)
    }

    // MARK: Rows

    private var rows: some View {
        VStack(spacing: 0) {
            if let failure = result.reloadFailure {
                FailureBanner(title: "Could not read more rows", failure: failure) { result.reloadFailure = nil }
                Hairline()
            }
            if let documents = result.set.documents, !documents.isEmpty {
                documentsBar
                Hairline()
                if query.showsDocuments { DocumentList(documents: documents, selection: $result.selection, commands: [.export]) } else { grid }
            } else {
                grid
            }
            if !result.set.notices.isEmpty {
                Hairline()
                Notices(notices: result.set.notices)
            }
            if result.set.isTruncated {
                Hairline()
                truncation
            }
        }
    }

    private var grid: some View {
        DataGrid("Rows of \(result.title)", content: result.content, selection: $result.selection, layout: $result.layout, actions: GridActions(menu: { _ in workspace.rowMenu([.export]) }))
            .overlay { if result.set.rows.isEmpty { EmptyState("No rows", message: "The query returned no rows.", symbol: "tablecells").background(Palette.surface).padding(.top, Metrics.barHeight) } }
    }

    private var documentsBar: some View {
        @Bindable var query = query
        return HStack {
            SegmentedNavigator("Show the documents as", selection: $query.showsDocuments, items: [(false, "Grid"), (true, "JSON")]).controlSize(.small).fixedSize()
            Spacer(minLength: 0)
        }
        .paneBar()
    }

    private var truncation: some View {
        PartialRowsBar(text: "Only the first \(result.set.rows.count.formatted()) rows are shown.") {
            if result.isReloading {
                ProgressView().controlSize(.mini)
                Text("Running it again…").foregroundStyle(Palette.textSecondary)
            } else if let limit = result.nextLimit {
                Button("Run again for up to \(limit.formatted()) rows") { query.loadMore() }
                    .controlSize(.small)
                    .disabled(query.phase != .idle)
                    .help("Runs the whole statement again with a higher limit. The data may have changed since the last time." + (query.context.chargesForReading ? " It is charged again too." : ""))
            } else {
                Text(result.kind == .read ? "Add conditions to the query to see others." : "Running it again to see more would also repeat what it changes.").foregroundStyle(Palette.textSecondary)
            }
        }
    }

    // MARK: Statements without rows

    private var message: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                Label {
                    Text(result.summary ?? "Done").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(Palette.success)
                }
                ForEach(Array(result.set.notices.enumerated()), id: \.offset) { NoticeText(text: $0.element) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.large)
        }
    }
}

/// What the server said besides the rows. Several messages stay folded until the user wants them.
struct Notices: View {
    let notices: [String]
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if notices.count == 1, let notice = notices.first {
                NoticeText(text: notice).lineLimit(3).padding(.horizontal, Spacing.medium).padding(.vertical, 6)
            } else {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.forward").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(isExpanded ? 90 : 0)).foregroundStyle(Palette.textSecondary)
                        Text("\(notices.count.formatted()) messages from the server")
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.text)
                    .padding(.horizontal, Spacing.medium)
                    .frame(height: Metrics.barHeight)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                if isExpanded {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) { ForEach(Array(notices.enumerated()), id: \.offset) { NoticeText(text: $0.element) } }
                            .padding(.horizontal, Spacing.medium)
                            .padding(.bottom, Spacing.small)
                    }
                    .frame(maxHeight: 120)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceBar)
    }
}

private struct NoticeText: View {
    let text: String

    var body: some View {
        Label {
            Text(text).foregroundStyle(Palette.text).textSelection(.enabled)
        } icon: {
            Image(systemName: "info.circle").foregroundStyle(Palette.info)
        }
        .font(.system(size: 12))
    }
}

// MARK: - Words

extension StatementResult.Outcome {
    var symbol: String {
        switch self {
        case .waiting: "clock"
        case .running: "play"
        case .finished: "checkmark"
        case .failed: "exclamationmark.triangle"
        case .stopped: "stop.circle"
        case .skipped: "minus"
        }
    }

    var tone: Tone {
        switch self {
        case .finished: .success
        case .failed: .danger
        case .waiting, .running, .stopped, .skipped: .neutral
        }
    }

    var name: String {
        switch self {
        case .waiting: "Waiting"
        case .running: "Running"
        case .finished: "Finished"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .skipped: "Not run"
        }
    }
}

extension StatementResult {
    /// `First 500 rows`, `3 rows changed`, or what the server says.
    var summary: String? {
        guard outcome == .finished else { return nil }
        if hasRows {
            let count = set.rows.count
            return count == 0 ? "No rows" : count == 1 ? "1 row" : set.isTruncated ? "First \(count.formatted()) rows" : "\(count.formatted()) rows"
        }
        if let changed = set.affectedRows, kind == .write { return changed == 1 ? "1 row changed" : changed == 0 ? "No rows changed" : "\(changed.formatted()) rows changed" }
        return set.commandTag.flatMap { $0.isEmpty ? nil : $0 } ?? "Done"
    }

    /// For its tab, where there is little room.
    var countText: String? {
        guard outcome == .finished else { return nil }
        if hasRows { return set.isTruncated ? "\(set.rows.count.formatted())+" : set.rows.count.formatted() }
        return kind == .write ? set.affectedRows.map { "\($0.formatted()) changed" } : nil
    }
}
