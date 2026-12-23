import DBCore
import DBDesign
import SwiftUI

/// The name of a column and an editor for its kind of value.
struct FieldView: View {
    let field: InspectedField
    let drafts: FieldDrafts
    let clipboard: any Clipboard
    let actions: RowInspector.Actions?
    let expand: () -> Void
    @FocusState private var isFocused: Bool

    private var column: ColumnInfo { field.column }
    private var isEditable: Bool { field.isEditable && actions != nil }
    private var error: String? { drafts.errors[field.index] }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            title
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.system(size: 11)).foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
            editor
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(column.name)
    }

    // MARK: Title

    private var title: some View {
        HStack(spacing: Spacing.xSmall) {
            if column.isPrimaryKey { Image(systemName: "key.fill").font(.system(size: 9)).foregroundStyle(Palette.warning).accessibilityLabel("Primary key") }
            Text(column.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Text(column.typeName).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1)
            if field.value.isApproximate { Text("Rounded").font(.system(size: 11)).foregroundStyle(Palette.warning).help(DBValue.approximateExplanation).accessibilityHint(DBValue.approximateExplanation) }
            if field.isEdited { Circle().fill(Palette.warning).frame(width: 6, height: 6).accessibilityLabel("Edited").help("Edited") }
            Spacer(minLength: 0)
            if isExpandable {
                Button("View whole value", systemImage: "arrow.up.left.and.arrow.down.right", action: expand).labelStyle(.iconOnly).buttonStyle(.bar).help("View whole value")
            }
            menu
        }
        .frame(height: 22)
        .help(column.comment ?? "")
    }

    private var isExpandable: Bool {
        switch field.value {
        case .json, .bytes: true
        case .text(let text): text.utf8.count > 80 || text.contains(where: \.isNewline)
        default: false
        }
    }

    private var menu: some View {
        Menu {
            Button("Copy value") { clipboard.copy(field.value.displayText ?? "NULL") }
            Button("Copy name") { clipboard.copy(column.name) }
            if isEditable, let actions {
                Divider()
                if column.isNullable { Button("Set to NULL") { choose(.null) }.disabled(field.value.isNull && !field.isServerDefault) }
                if [.text, .other].contains(column.kind) { Button("Set to empty text") { choose(.text("")) }.disabled(field.value == .text("")) }
                Button("Revert") {
                    drafts.discard(field.index)
                    actions.revert(field.index)
                }
                .disabled(!field.isEdited && drafts.texts[field.index] == nil)
            }
        } label: {
            Label("Actions for \(column.name)", systemImage: "ellipsis").labelStyle(.iconOnly).font(.system(size: 11)).frame(width: 22, height: 20).contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.bar)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func choose(_ input: GridInput) {
        drafts.discard(field.index)
        actions?.set(input, field.index)
    }

    // MARK: Editor

    @ViewBuilder private var editor: some View {
        if !isEditable || field.isLong {
            preview
        } else if column.kind == .boolean {
            BooleanEditor(value: field.value, isServerDefault: field.isServerDefault, column: column, choose: choose)
        } else if column.kind == .enumeration, !column.enumValues.isEmpty {
            EnumerationEditor(field: field, choose: choose)
        } else {
            textField
        }
    }

    private var textField: some View {
        TextField(column.name, text: draft, prompt: Text(placeholder).foregroundStyle(Palette.textSecondary), axis: .vertical)
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(Typography.dataFont)
            .lineLimit(1...(column.kind == .json ? 12 : 6))
            .autocorrectionDisabled()
            .focused($isFocused)
            .onSubmit { actions?.commit(field.index) }
            .onChange(of: isFocused) { _, isFocused in if !isFocused { actions?.commit(field.index) } }
            .onExitCommand { drafts.discard(field.index) }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(Palette.surface, in: .rect(cornerRadius: Metrics.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.cornerRadius)
                    .strokeBorder(error != nil ? AnyShapeStyle(Palette.danger) : isFocused ? AnyShapeStyle(.tint) : AnyShapeStyle(Palette.outline), lineWidth: isFocused || error != nil ? 2 : 1)
            }
            .accessibilityLabel(column.name)
            .accessibilityHint(error ?? column.typeName)
    }

    private var draft: Binding<String> {
        Binding { drafts.texts[field.index] ?? field.value.displayText ?? "" } set: { text in
            // The field writes its own text when it gets the focus, which is not an edit.
            guard text != drafts.texts[field.index] ?? field.value.displayText ?? "" else { return }
            drafts.write(text, in: field.index)
        }
    }

    private var placeholder: String { field.isServerDefault ? "DEFAULT" : field.value.isNull ? "NULL" : "Empty text" }

    // MARK: Read-only

    private var preview: some View {
        Text(previewText.text)
            .font(Typography.dataFont)
            .italic(previewText.isPlaceholder)
            .foregroundStyle(previewText.isPlaceholder ? Palette.textSecondary : Palette.text)
            .lineLimit(6)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(column.name)
            .accessibilityValue(previewText.text)
    }

    private var previewText: (text: String, isPlaceholder: Bool) {
        switch field.value {
        case .null: return (field.isAbsent ? "Not in this document" : field.isServerDefault ? "DEFAULT" : "NULL", true)
        case .bytes(let data):
            let size = Int64(data.count).formatted(.byteCount(style: .binary))
            return data.isEmpty ? ("No bytes", true) : ("\(DBValue.bytes(data.prefix(24)).displayText ?? "")\(data.count > 24 ? "…" : "")\n\(size)", false)
        case let value:
            let text = value.displayText ?? ""
            let start = text.prefix(500)
            return text.isEmpty ? ("Empty text", true) : (start.endIndex < text.endIndex ? start + "…" : text, false)
        }
    }
}

private struct BooleanEditor: View {
    private enum Choice: Hashable { case yes, no, null }

    let value: DBValue
    let isServerDefault: Bool
    let column: ColumnInfo
    let choose: (GridInput) -> Void

    var body: some View {
        HStack(spacing: Spacing.small) {
            picker
            if isServerDefault { Text("DEFAULT").font(Typography.dataFont).foregroundStyle(Palette.textSecondary) }
        }
    }

    private var picker: some View {
        Picker(column.name, selection: Binding { current } set: { new in
            switch new {
            case .yes?: choose(.text("true"))
            case .no?: choose(.text("false"))
            case .null?: choose(.null)
            case nil: break
            }
        }) {
            Text("true").tag(Choice?.some(.yes))
            Text("false").tag(Choice?.some(.no))
            if column.isNullable { Text("NULL").tag(Choice?.some(.null)) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    /// MySQL gives its booleans as numbers.
    private var current: Choice? {
        if isServerDefault { return nil }
        return switch value.displayText {
        case nil: .null
        case "true"?, "1"?: .yes
        case "false"?, "0"?: .no
        default: nil
        }
    }
}

private struct EnumerationEditor: View {
    let field: InspectedField
    let choose: (GridInput) -> Void

    var body: some View {
        Picker(field.column.name, selection: Binding { field.value.displayText } set: { choose($0.map(GridInput.text) ?? .null) }) {
            if field.column.isNullable || field.value.isNull { Text(field.isServerDefault ? "DEFAULT" : "NULL").italic().tag(String?.none) }
            // A `set` of MySQL can have several values at once.
            if let value = field.value.displayText, !field.column.enumValues.contains(value) { Text(value).tag(String?.some(value)) }
            ForEach(field.column.enumValues, id: \.self) { Text($0).tag(String?.some($0)) }
        }
        .labelsHidden()
        .buttonSizing(.flexible)
    }
}
