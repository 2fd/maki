import DBCore
import DBDesign
import SwiftUI

/// The bar at the bottom: rows, time, page, changes to save and server (WIN-7).
struct StatusBar: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        HStack(spacing: Spacing.medium) {
            switch workspace.selectedTab?.content {
            case .table(let table): if table.face == .structure { StructureStatus(table: table) } else { TableStatus(table: table) }
            case .query(let query): QueryStatus(query: query)
            case .key(let key): KeyStatus(key: key)
            case .statistics, nil: Spacer(minLength: 0)
            }
            if let server = workspace.link.server {
                // In a narrow window, no version is better than half of it.
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: "\(server.product) \(server.version)").fixedSize().help("Version of the server")
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(-1)
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Spacing.medium)
        .frame(height: Metrics.barHeight)
        .background(Palette.surfaceBar)
        .overlay(alignment: .top) { Hairline() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Status")
    }
}

private struct TableStatus: View {
    @Environment(WorkspaceModel.self) private var workspace
    let table: TableTabModel

    var body: some View {
        HStack(spacing: 6) {
            if table.isLoading, table.page != nil { ProgressView().controlSize(.mini) }
            Text(table.rowsText).foregroundStyle(Palette.text).lineLimit(1)
            if let result = table.page?.result, !table.isLoading {
                Text("· \(result.duration.shortText)").lineLimit(1)
                if let read = result.readText { ReadCount(text: read, service: table.context.connection.serviceKind) }
            }
            if table.offersCount {
                Button { workspace.perform(.countRows) } label: { Label(WorkspaceCommand.countRows.title, systemImage: WorkspaceCommand.countRows.symbol).labelIconToTitleSpacing(4).font(.system(size: 11)) }
                    .buttonStyle(.bar)
                    .help(table.countHelp)
            }
        }
        .fixedSize()
        Spacer(minLength: 0)
        if table.canPerform(.previousPage) || table.canPerform(.nextPage) {
            pager
            Spacer(minLength: 0)
        }
        if table.unsavedChangeCount > 0 {
            Button { workspace.perform(.saveChanges) } label: {
                Label(table.unsavedChangeCount == 1 ? "1 change to save" : "\(table.unsavedChangeCount.formatted()) changes to save", systemImage: "pencil").foregroundStyle(Palette.warning)
            }
            .buttonStyle(.bar)
            .fixedSize()
            .help(WorkspaceCommand.saveChanges.tooltip())
            CommandButton(.discardChanges, title: "Discard").labelStyle(.titleOnly).buttonStyle(.bar).fixedSize()
        }
    }

    private var pager: some View {
        HStack(spacing: 2) {
            CommandButton(.firstPage)
            CommandButton(.previousPage)
            Text(table.pageText).foregroundStyle(Palette.text).frame(minWidth: 72).padding(.horizontal, Spacing.xSmall)
            CommandButton(.nextPage)
            CommandButton(.lastPage)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bar)
        .fixedSize()
    }
}

/// The rows are not on screen, so what there is to say is about the columns.
private struct StructureStatus: View {
    let table: TableTabModel

    var body: some View {
        if table.structure.isLoading { ProgressView().controlSize(.mini) }
        Text(table.structureText).foregroundStyle(Palette.text).lineLimit(1)
        Spacer(minLength: 0)
    }
}

/// The statement that runs, or the result in front.
private struct QueryStatus: View {
    let query: QueryTabModel

    var body: some View {
        HStack(spacing: 6) {
            if query.isRunning, let start = query.runningSince {
                ProgressView().controlSize(.mini)
                Text(query.runningText).foregroundStyle(Palette.text)
                TimelineView(.periodic(from: start, by: 1)) { time in
                    let elapsed = Duration.seconds(time.date.timeIntervalSince(start))
                    if elapsed >= .seconds(1) { Text("· \(elapsed.secondsText)") }
                }
            } else if query.isEstimating {
                ProgressView().controlSize(.mini)
                Text("Asking how much it reads…").foregroundStyle(Palette.text)
            } else if let result = query.selectedResult {
                Text(result.summary ?? result.outcome.name).foregroundStyle(Palette.text)
                if result.outcome == .finished {
                    Text("· \(result.set.duration.shortText)")
                    if let read = result.set.readText { ReadCount(text: read, service: query.context.connection.serviceKind) }
                }
                if let place = query.selectedPlace { Text("· \(place)") }
            }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
    }
}

/// What a service charges for, which is not how many rows it returned (D1-4).
private struct ReadCount: View {
    let text: String
    let service: ServiceKind
    var body: some View { Text("· \(text)").lineLimit(1).help("\(service.displayName) charges for the rows that it reads, and not for the ones that it returns.") }
}

extension ResultSet {
    /// `12,345 rows read`
    var readText: String? { rowsRead.map { "\(max($0, 0).counted(("row", "rows"))) read" } }
}

private extension TableTabModel {
    var countHelp: String {
        context.connection.serviceKind == .bigquery ? "BigQuery knows the rows of a table for free. With a filter, or in a view, it says the cost first."
            : "\(context.chargingService) reads every \(rowNoun.singular) to count them, and charges for that."
    }
}

/// How much of the key is on screen, and how long it took.
private struct KeyStatus: View {
    let key: KeyTabModel

    var body: some View {
        HStack(spacing: 6) {
            if key.isLoading { ProgressView().controlSize(.mini) }
            if key.loaded != nil {
                if key.hasElements { Text(key.elementsText).foregroundStyle(Palette.text) }
                if !key.isLoading { Text(key.hasElements ? "· \(key.duration.shortText)" : key.duration.shortText) }
            }
        }
        .lineLimit(1)
        Spacer(minLength: 0)
    }
}

extension KeyTabModel {
    /// `First 500 of 640 elements`, `5 fields`
    var elementsText: String {
        let all = elementCount.counted(type.elementNoun)
        return isCut ? "First \(content.rows.count.formatted()) of \(all)" : all
    }
}

extension QueryTabModel {
    /// `Running statement 2 of 5`
    var runningText: String {
        if phase == .stopping { return "Stopping…" }
        guard results.count > 1, let index = results.firstIndex(where: \.isRunning) else { return "Running…" }
        return "Running statement \((index + 1).formatted()) of \(results.count.formatted())"
    }

    /// `Statement 2 of 5`
    var selectedPlace: String? {
        guard results.count > 1, let index = results.firstIndex(where: { $0.id == selectedResultID }) else { return nil }
        return "Statement \((index + 1).formatted()) of \(results.count.formatted())"
    }
}

extension TableTabModel {
    /// `1–500 of 12,345 rows`
    var rowsText: String {
        guard let page else { return "" }
        let noun: (singular: String, plural: String) = page.request.filter == .none ? rowNoun : ("matching \(rowNoun.singular)", "matching \(rowNoun.plural)")
        let range = page.range
        if case .known(let count) = total, !count.isEstimate, range.count == count.value || range.isEmpty {
            return count.value == 0 ? "No \(noun.plural)" : count.value.counted(noun)
        }
        let shown = range.isEmpty ? "No \(rowNoun.plural) on this page" : "\((range.lowerBound + 1).formatted())–\(range.upperBound.formatted())"
        return switch total {
        case .known(let count): "\(shown) of \(count.isEstimate ? "about " : "")\(count.value.counted(noun))"
        case .counting: "\(shown), counting…"
        case .unknown: range.isEmpty ? shown : "\(shown) \(noun.plural)"
        }
    }

    /// `Page 2 of 25`
    var pageText: String {
        guard request.limit > 0 else { return "" }
        // After a page that the server cut, the next ones do not start where a page usually does.
        guard request.offset % request.limit == 0 else { return "From row \((request.offset + 1).formatted())" }
        let page = "Page \((request.offset / request.limit + 1).formatted())"
        guard case .known(let count) = total, !count.isEstimate, count.value > 0 else { return page }
        return "\(page) of \(((count.value - 1) / request.limit + 1).formatted())"
    }

    /// `10 columns · 4 indexes`
    var structureText: String {
        guard let structure = structure.value else { return "" }
        let columns = structure.columns.count.counted(holdsDocuments ? ("field", "fields") : ("column", "columns"))
        return "\(columns) · \(structure.indexes.count.counted(("index", "indexes")))"
    }
}

extension Duration {
    /// `4 s`, `2 min 5 s`: for a clock that goes on.
    var secondsText: String { self < .seconds(60) ? "\(Int(self / .seconds(1))) s" : shortText }

    /// `23 ms`, `1.4 s`, `2 min 5 s`
    var shortText: String {
        let seconds = self / .seconds(1)
        if seconds < 0.001 { return "<1 ms" }
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) ms" }
        if seconds < 60 { return "\(seconds.formatted(.number.precision(.fractionLength(0...1)))) s" }
        let whole = Int(min(seconds.rounded(), 1e12)), (hours, minutes, rest) = (whole / 3600, whole % 3600 / 60, whole % 60)
        return [hours > 0 ? "\(hours.formatted()) h" : nil, minutes > 0 ? "\(minutes) min" : nil, rest > 0 ? "\(rest) s" : nil].compactMap(\.self).joined(separator: " ")
    }
}
