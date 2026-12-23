import DBCore
import DBDesign
import SwiftUI

/// The sheet to export the rows of a table (DAT-6).
struct ExportView: View {
    @Bindable var export: ExportModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            Text("Export “\(export.name)”").font(.system(size: 15, weight: .semibold)).lineLimit(2)
            switch export.phase {
            case .choosing, .failed: options
            case .running(let rows): running(rows)
            case .finished(let url, let rows, let shortfall): finished(url, rows, shortfall)
            }
            if case .failed(let failure) = export.phase {
                SheetFailure(title: "The export did not finish", failure: failure)
            }
            HStack(spacing: Spacing.small) {
                Spacer()
                buttons
            }
        }
        .sheetLayout(width: 440)
    }

    // MARK: Options

    private var options: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.medium, verticalSpacing: Spacing.medium) {
            GridRow {
                fieldLabel("Format")
                Picker("Format", selection: $export.format) { ForEach(export.formats, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            GridRow {
                fieldLabel("Rows")
                VStack(alignment: .leading, spacing: 6) {
                    if export.canReadAll || !export.selection.rows.isEmpty {
                        Picker("Rows", selection: $export.scope) {
                            if export.canReadAll { Text(allTitle).tag(ExportModel.Scope.all) }
                            Text(pageTitle).tag(ExportModel.Scope.page)
                            if !export.selection.rows.isEmpty { Text("Selected rows (\(export.selection.rows.count.formatted()))").tag(ExportModel.Scope.selection) }
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                    } else {
                        Text(pageTitle)
                    }
                    if export.page.isTruncated, !export.canReadAll {
                        Text("The query has more rows. To export them, show them first.").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                    }
                    if let cost = export.costNote, export.scope == .all { Text(cost).font(.system(size: 11)).foregroundStyle(Palette.textSecondary) }
                    if export.hasUnsavedChanges {
                        Text(export.scope == .all ? "Changes that are not saved are left out." : "Includes changes that are not saved.").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                    }
                }
            }
            if export.format == .csv {
                GridRow {
                    fieldLabel("Options")
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Column names in the first line", isOn: $export.includesHeader)
                        Toggle("Stop spreadsheets from running formulas", isOn: $export.protectsFormulas)
                            .help("Adds an apostrophe before cells that start with =, +, - or @.")
                    }
                }
            }
        }
        .font(.system(size: 13))
    }

    private var pageTitle: String {
        let count = export.page.rows.count.formatted()
        return export.canReadAll ? "This page (\(count))" : export.page.isTruncated ? "The first \(count) rows" : "All rows (\(count))"
    }

    private var allTitle: String {
        let title = export.isFiltered ? "All matching rows" : "All rows"
        guard case .known(let count) = export.total else { return title }
        return "\(title) (\(count.isEstimate ? "about " : "")\(count.value.formatted()))"
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(Palette.textSecondary).gridColumnAlignment(.trailing).accessibilityHidden(true)
    }

    // MARK: Progress

    private func running(_ rows: Int) -> some View {
        let count: Int? = switch (export.scope, export.total) {
        case (.all, .known(let count)): max(count.value, 1)
        case (.all, _): nil
        case (.page, _): export.page.rows.count
        case (.selection, _): export.selection.rows.count
        }
        return VStack(alignment: .leading, spacing: Spacing.small) {
            if let count { ProgressView(value: Double(min(rows, count)), total: Double(max(count, 1))) } else { ProgressView().progressViewStyle(.linear) }
            Text("\(rows.formatted()) rows written").monospacedDigit().foregroundStyle(Palette.textSecondary)
        }
    }

    private func finished(_ url: URL, _ rows: Int, _ shortfall: ExportModel.Shortfall?) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Label {
                Text("\(rows.formatted()) rows saved in “\(url.lastPathComponent)”.").lineLimit(3)
            } icon: {
                Image(systemName: "checkmark.circle").foregroundStyle(Palette.success)
            }
            switch shortfall {
            case .noKey: SheetNote.warning("There are more rows. The table has no unique key, so only the first \(rows.formatted()) could be exported.")
            case .cutPage: SheetNote.warning("The page is not complete: the server cut it because it is too large. Export all the rows to get the rest.")
            case nil: EmptyView()
            }
            ForEach(export.notices, id: \.self) { SheetNote.warning($0) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var buttons: some View {
        switch export.phase {
        case .choosing, .failed:
            Button("Cancel", action: export.cancel).keyboardShortcut(.cancelAction)
            Button("Export…", action: export.start).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        case .running: Button("Stop", action: export.cancel).keyboardShortcut(.cancelAction)
        case .finished(let url, _, _):
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Done", action: export.cancel).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}
