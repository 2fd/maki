import DBCore
import DBDesign
import DBStore
import SwiftUI

/// The content of the agent activity window (SEC-3): what was asked, by whom, and how it ended. Never what a query returned.
public struct AgentActivityView: View {
    @Bindable private var model: AgentActivityModel

    public init(_ model: AgentActivityModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.medium) {
                SearchField(text: $model.searchText, prompt: "Search requests and connections").frame(maxWidth: 320)
                Spacer(minLength: 0)
                if model.state == .loaded, !model.items.isEmpty { Text(count).font(.system(size: 11)).foregroundStyle(Palette.textSecondary) }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(Palette.surfaceBar)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 380)
        .task { await model.follow() }
    }

    private var count: String {
        let requests = model.items.count == 1 ? "1 request" : "\(model.items.count.formatted()) requests"
        return model.hasMore ? "Newest \(requests)" : requests
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading: LoadingState()
        case .failed(let message): ErrorState("The activity could not be read", message: message) { Task { await model.load() } }
        case .loaded where model.items.isEmpty && model.isSearching:
            EmptyState("No matches", message: "No request mentions “\(model.searchText)”.", symbol: "magnifyingglass", actionTitle: "Clear search") { model.searchText = "" }
        case .loaded where model.items.isEmpty:
            EmptyState("No agent activity yet", message: "Requests made with \(AppIdentity.cliName) show up here, including the ones you deny.", symbol: "terminal")
        case .loaded:
            HStack(spacing: 0) {
                ActivityTable(model: model)
                // Without it, the requests have the whole width.
                if let item = model.selected {
                    Divider()
                    ActivityDetail(item: item, statement: model.statement, running: model.running).frame(width: 330).background(Palette.surfaceBar)
                }
            }
        }
    }
}

private struct ActivityTable: View {
    @Bindable var model: AgentActivityModel

    var body: some View {
        Table(of: ActivityItem.self, selection: $model.selection) {
            TableColumn("Outcome") { OutcomeCell(item: $0) }
            .width(min: 84, ideal: 88, max: 110)
            TableColumn("When") { item in
                Text(item.entry.date, format: Self.dateFormat(item.entry.date)).monospacedDigit()
            }
            .width(min: 70, ideal: 106, max: 120)
            // Limits, so that the request takes what is left of a wide window.
            TableColumn("Requester") { item in Text(item.requester?.name ?? "Unknown").help(item.requester?.fullChain ?? "") }.width(min: 60, ideal: 72, max: 120)
            TableColumn("Connection") { item in Text(item.entry.connectionName).help(item.entry.connectionName) }.width(min: 70, ideal: 104, max: 170)
            TableColumn("Request") { item in
                Text(item.summary).font(item.isStatement ? Typography.dataFont : .system(size: 12)).help(item.summary)
            }
            .width(min: 140, ideal: 170)
        } rows: {
            ForEach(model.items) { TableRow($0) }
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.hasMore {
                Button("Load older requests") { Task { await model.loadMore() } }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.small)
                    .background(Palette.surfaceBar)
                    .overlay(alignment: .top) { Divider() }
            }
        }
    }

    /// The day only when it is not today.
    private static func dateFormat(_ date: Date) -> Date.FormatStyle {
        Calendar.current.isDateInToday(date) ? .dateTime.hour().minute().second() : .dateTime.month(.abbreviated).day().hour().minute()
    }
}

private struct OutcomeCell: View {
    let item: ActivityItem

    var body: some View {
        let outcome = item.outcome
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: outcome.symbol)
                .frame(width: 14)
                .rowForeground(outcome.tone.color)
                .accessibilityHidden(true)
            Text(outcome.title)
        }
    }
}
