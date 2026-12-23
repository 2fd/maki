import DBCore
import DBDesign
import DBStore
import SwiftUI

/// What was run on this connection, by day (QRY-4). One click shows a statement in a tab; nothing runs by itself.
struct HistoryNavigator: View {
    @Environment(WorkspaceModel.self) private var workspace
    @State private var isClearing = false

    private var history: HistoryList { workspace.context.history }

    var body: some View {
        @Bindable var history = history
        VStack(spacing: Spacing.small) {
            SearchField(text: $history.search, prompt: "Search history").padding(.horizontal, Spacing.medium)
            content.frame(maxHeight: .infinity)
        }
        // Agents may have added entries since the last time.
        .task { history.load() }
        .confirmationDialog("Clear the history of “\(workspace.connection.name)”?", isPresented: $isClearing) {
            Button("Clear history", role: .destructive) { history.clear() }
        } message: {
            Text("The record of what agents ran here is deleted too. This cannot be undone.")
        }
    }

    @ViewBuilder private var content: some View {
        if let entries = history.entries.value, !entries.isEmpty {
            rows(entries)
        } else if let failure = history.entries.failure {
            ErrorState("Could not load the history", message: failure.message, detail: failure.detail) { history.load() }
        } else if history.entries.value == nil {
            Delayed { LoadingState() }
        } else if history.search.isEmpty {
            EmptyState("No history", message: "What you run appears here.", symbol: "clock")
        } else {
            EmptyState("No matches", message: "Nothing contains “\(history.search)”.", symbol: "magnifyingglass", actionTitle: "Clear search") { history.search = "" }
        }
    }

    private func rows(_ entries: [HistoryEntry]) -> some View {
        List(selection: selection) {
            ForEach(HistoryDay.days(of: entries)) { day in
                Section {
                    ForEach(day.entries) { entry in
                        HistoryRow(entry: entry).tag(entry.id).onAppear { if entry.id == entries.last?.id { history.loadMore() } }
                    }
                } header: {
                    Text(day.title()).font(Typography.labelFont).foregroundStyle(Palette.textSecondary)
                }
            }
        }
        .sidebarList()
        .contextMenu(forSelectionType: HistoryEntry.ID.self) { ids in
            if let entry = entry(ids.first) {
                if entry.kind == .statement {
                    Button("Open in new tab") { workspace.open(entry) }
                    Button("Insert at the cursor") { workspace.insert(entry) }.disabled(workspace.selectedTab?.query == nil)
                    Button("Copy statement") { workspace.context.services.clipboard.copy(entry.statement) }
                    Divider()
                }
                if let file = entry.fileToShow {
                    Button("Show in Finder") { workspace.showInFinder(file) }.disabled(workspace.transfers.services == nil)
                    Divider()
                }
                Button("Delete from history") { history.delete(entry.id) }
            }
            Button("Clear history…", role: .destructive) { isClearing = true }
        } primaryAction: { ids in
            if let entry = entry(ids.first) { workspace.open(entry) }
        }
        .onDeleteCommand { if let id = selection.wrappedValue { history.delete(id) } }
        .accessibilityLabel("History")
    }

    private func entry(_ id: HistoryEntry.ID?) -> HistoryEntry? { history.entries.value?.first { $0.id == id } }

    /// The statement of the tab in front.
    private var selection: Binding<HistoryEntry.ID?> {
        Binding { workspace.selectedTab?.query?.historyID } set: { id in
            if let entry = entry(id) { workspace.open(entry, isPreview: true) }
        }
    }
}

struct HistoryDay: Identifiable {
    let id: Date
    var entries: [HistoryEntry]

    /// Neighbours of the same day, in the order in which they come.
    static func days(of entries: [HistoryEntry], calendar: Calendar = .current) -> [HistoryDay] {
        entries.reduce(into: []) { days, entry in
            let start = calendar.startOfDay(for: entry.date)
            // The clock of the computer can go back, and two groups cannot have the same identity.
            if let index = days.firstIndex(where: { $0.id == start }) { days[index].entries.append(entry) } else { days.append(HistoryDay(id: start, entries: [entry])) }
        }
    }

    /// `Today`, `Yesterday`, or the date.
    func title(calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(id) { return "Today" }
        if calendar.isDateInYesterday(id) { return "Yesterday" }
        let isThisYear = calendar.isDate(id, equalTo: .now, toGranularity: .year)
        return id.formatted(isThisYear ? .dateTime.weekday(.wide).day().month(.wide) : .dateTime.day().month(.wide).year())
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: entry.status.symbol).font(.system(size: 10, weight: .medium)).rowForeground(entry.status.tone.color).frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.statement.shortened(to: 100)).font(.system(size: 11.5, design: entry.kind == .statement ? .monospaced : .default)).lineLimit(1)
                HStack(spacing: 6) {
                    if entry.origin == .agent { Badge("Agent", tone: .info) }
                    Text(facts).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
        .help([entry.statement.shortened(to: 400), entry.errorMessage].compactMap(\.self).joined(separator: "\n\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.statement.shortened(to: 100))
        .accessibilityValue((entry.origin == .agent ? ["By an agent", facts] : [facts]).joined(separator: ", "))
    }

    private var facts: String {
        let noun = entry.kind == .dump || entry.kind == .restore ? entry.engine?.itemNoun : nil
        let rows = entry.rowCount.map { $0.counted(noun ?? ("row", "rows")) }
        // What it left out is in the help of the row (DMP-4).
        let warnings = entry.status == .succeeded && entry.errorMessage != nil ? "With warnings" : nil
        let duration = entry.duration.map { Duration.seconds(max($0, 0)).shortText }
        let size = entry.file?.bytes.map(\.fileSizeText)
        return [entry.date.formatted(date: .omitted, time: .shortened), warnings, entry.status == .succeeded ? rows : entry.status.name, size, duration].compactMap(\.self).joined(separator: " · ")
    }
}

private extension HistoryStatus {
    var symbol: String {
        switch self {
        case .succeeded: "checkmark"
        case .failed: "exclamationmark.triangle"
        case .cancelled: "stop.circle"
        case .denied, .blocked: "hand.raised"
        case .outcomeUnknown: "questionmark.circle"
        case .running: "play.circle"
        }
    }

    var tone: Tone {
        switch self {
        case .failed: .danger
        case .outcomeUnknown: .warning
        // Most of them went well, and what stands out must be the rest.
        case .succeeded, .cancelled, .denied, .blocked, .running: .neutral
        }
    }

    var name: String {
        switch self {
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .cancelled: "Stopped"
        case .denied: "Denied"
        case .blocked: "Blocked"
        case .outcomeUnknown: "Result unknown"
        case .running: "Running"
        }
    }
}
