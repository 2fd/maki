import DBDesign
import SwiftUI

/// The state of a Memcached server: the numbers that matter most, and everything else as the server says it (KV-3).
struct StatisticsTabView: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var statistics: StatisticsTabModel

    var body: some View {
        VStack(spacing: 0) {
            if let summary = statistics.summary, !summary.figures.isEmpty {
                Figures(figures: summary.figures)
                Hairline()
            }
            HStack(spacing: Spacing.small) {
                SegmentedNavigator("Topic", selection: $statistics.topic, items: StatisticsTabModel.Topic.allCases.map { ($0, $0.title) }).controlSize(.small).fixedSize()
                if statistics.entries.isLoading { ProgressView().controlSize(.mini) }
                Spacer(minLength: 0)
                SearchField(text: $statistics.filter, prompt: "Filter names").controlSize(.small).frame(maxWidth: 200)
            }
            .paneBar()
            Hairline()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.surface)
    }

    @ViewBuilder private var content: some View {
        if let entries = statistics.entries.value {
            let shown = statistics.shownEntries
            if !shown.isEmpty {
                Table(shown) {
                    TableColumn("Name") { Text($0.name).fontWeight(.medium).help($0.name) }.width(min: 140, ideal: 260)
                    TableColumn("Value") { Text($0.value).font(Typography.dataFont).textSelection(.enabled).help($0.value) }.width(min: 120, ideal: 320)
                }
                .structureStyle()
            } else if entries.isEmpty {
                EmptyState("No statistics", message: "The server has nothing to say about \(statistics.topic.title.lowercased()).", symbol: WorkspaceCommand.showStatistics.symbol)
            } else {
                EmptyState("No matches", message: "No name contains “\(statistics.filter)”.", symbol: "magnifyingglass", actionTitle: "Clear filter") { statistics.filter = "" }
            }
        } else if let failure = statistics.entries.failure {
            ErrorState("Could not read the statistics", message: failure.message, detail: failure.detail, retry: statistics.load)
        } else {
            Delayed { LoadingState("Reading the statistics…") { workspace.perform(.stop) } }
        }
    }
}

private struct Figures: View {
    let figures: [ServerSummary.Figure]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: Spacing.large, alignment: .topLeading)], alignment: .leading, spacing: Spacing.large) {
            ForEach(figures) { figure in
                VStack(alignment: .leading, spacing: 2) {
                    Text(figure.name).font(Typography.labelFont).foregroundStyle(Palette.textSecondary)
                    Text(figure.value).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                    Text(figure.note ?? " ").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                }
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(figure.name)
                .accessibilityValue([figure.value, figure.note].compactMap(\.self).joined(separator: ", "))
            }
        }
        .padding(Spacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
