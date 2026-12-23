import DBCore
import DBDesign
import SwiftUI

/// Conditions on the rows, or a free `WHERE` (DAT-3). Nothing is sent until the user applies it.
struct FilterBar: View {
    @Bindable var table: TableTabModel
    @FocusState private var focused: FilterCondition.ID?
    @FocusState private var isTextFocused: Bool

    private var isDocument: Bool { table.holdsDocuments }
    private var isApplied: Bool { table.filter.rowFilter == table.request.filter }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            switch table.filter.mode {
            case .conditions: conditions
            case .text: text
            }
            footer
        }
        .controlSize(.small)
        .padding(Spacing.small)
        .background(Palette.surfaceBar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filters")
        .task { if table.filter.mode == .text { isTextFocused = true } else { focused = table.filter.conditions.first?.id } }
    }

    // MARK: Conditions

    @ViewBuilder private var conditions: some View {
        let rows = VStack(spacing: Spacing.xSmall + 2) {
            ForEach(Array($table.filter.conditions.enumerated()), id: \.element.id) { index, $condition in
                HStack(spacing: Spacing.small) {
                    conjunction(at: index)
                    ConditionRow(condition: $condition, columns: table.filterColumns, focused: $focused, setColumn: { table.filter.setColumn($0, of: condition.id) }, submit: table.applyFilter)
                    rowButtons(condition)
                }
            }
        }
        if table.filter.conditions.count > Self.visibleConditions {
            ScrollView { rows }.frame(height: CGFloat(Self.visibleConditions) * 28)
        } else {
            rows
        }
    }

    private static let visibleConditions = 6

    @ViewBuilder private func conjunction(at index: Int) -> some View {
        Group {
            if index == 0 {
                Text("Where").foregroundStyle(Palette.textSecondary)
            } else if index == 1 {
                Picker("Combine with", selection: $table.filter.matchesAll) {
                    Text("and").tag(true)
                    Text("or").tag(false)
                }
                .labelsHidden()
            } else {
                Text(table.filter.matchesAll ? "and" : "or").foregroundStyle(Palette.textSecondary)
            }
        }
        .font(.system(size: 11))
        .frame(width: 56, alignment: .trailing)
    }

    private func rowButtons(_ condition: FilterCondition) -> some View {
        HStack(spacing: 0) {
            Button("Remove condition", systemImage: "minus") {
                table.filter.conditions.removeAll { $0.id == condition.id }
                if table.filter.conditions.isEmpty {
                    table.isFilterBarVisible = false
                    table.clearFilter()
                }
            }
            .help("Remove condition")
            Button("Add condition", systemImage: "plus") {
                focused = table.filter.addCondition(after: condition.id, column: condition.column)
            }
            .help("Add condition")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bar)
    }

    // MARK: Text

    private var text: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Text(isDocument ? "Find" : "Where").font(.system(size: 11)).foregroundStyle(Palette.textSecondary).frame(width: 56, alignment: .trailing)
            TextField(isDocument ? "Find filter" : "WHERE condition", text: $table.filter.text, prompt: Text(verbatim: isDocument ? #"{status: "active", age: {$gt: 21}}"# : "total > 100 AND status = 'paid'"), axis: .vertical)
                .font(Typography.dataFont)
                .lineLimit(1...6)
                .focused($isTextFocused)
                .accessibilityLabel(isDocument ? "Find filter" : "WHERE condition")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit(table.applyFilter)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: Spacing.small) {
            Picker("Write the filter as", selection: $table.filter.mode) {
                Text("Conditions").tag(FilterDraft.Mode.conditions)
                Text(isDocument ? "Find filter" : "SQL").tag(FilterDraft.Mode.text)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.leading, 56 + Spacing.small)
            Spacer(minLength: 0)
            if table.request.filter != .none, !isApplied { Text("Not applied yet").font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1) }
            Button("Clear") { table.clearFilter() }
                .disabled(table.filter == FilterDraft(mode: table.filter.mode) && table.request.filter == .none)
            Button("Apply", action: table.applyFilter)
                .buttonStyle(.borderedProminent)
                .disabled(isApplied && table.failure == nil)
        }
        .onChange(of: table.filter.mode) { _, mode in
            if mode == .conditions, table.filter.conditions.isEmpty { table.filter.addCondition(column: table.filterColumns.first?.name ?? "") }
        }
    }
}

private struct ConditionRow: View {
    @Binding var condition: FilterCondition
    let columns: [ColumnInfo]
    let focused: FocusState<FilterCondition.ID?>.Binding
    let setColumn: (ColumnInfo) -> Void
    let submit: () -> Void

    private var column: ColumnInfo? { columns.first { $0.name == condition.column } }

    var body: some View {
        HStack(spacing: Spacing.small) {
            Toggle("Use this condition", isOn: $condition.isEnabled).labelsHidden().toggleStyle(.checkbox).help("Use this condition")
            Group {
                Picker("Column", selection: Binding { condition.column } set: { name in if let column = columns.first(where: { $0.name == name }) { setColumn(column) } }) {
                    ForEach(columns) { Text($0.name).tag($0.name) }
                }
                .frame(minWidth: 90, idealWidth: 160, maxWidth: 160)
                Picker("Operator", selection: $condition.op) {
                    ForEach(FilterOperator.options(for: column?.kind ?? .other), id: \.self) { Text($0.title).accessibilityLabel($0.spokenTitle).tag($0) }
                }
                .frame(minWidth: 80, idealWidth: 124, maxWidth: 124)
                if condition.op.needsValue { value } else { Spacer(minLength: 0) }
            }
            .labelsHidden()
            .buttonSizing(.flexible)
            .disabled(!condition.isEnabled)
        }
    }

    @ViewBuilder private var value: some View {
        let isExact = condition.op == .equals || condition.op == .notEquals
        if isExact, column?.kind == .boolean {
            choices(["true", "false"])
        } else if isExact, let values = column?.enumValues, !values.isEmpty {
            choices(values)
        } else {
            TextField("Value", text: $condition.value, prompt: Text(condition.op == .inList ? "a, b, c" : "Value"))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityLabel("Value")
                .focused(focused, equals: condition.id)
                .onSubmit(submit)
        }
    }

    private func choices(_ values: [String]) -> some View {
        Picker("Value", selection: $condition.value) {
            if !values.contains(condition.value) { Text("Choose a value").tag(condition.value) }
            ForEach(values, id: \.self) { Text($0).tag($0) }
        }
        .frame(maxWidth: .infinity)
    }
}
