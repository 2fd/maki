import DBCore
import DBDesign
import SwiftUI

/// The content of a key tab: which key it is, and its value.
struct KeyTabView: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var key: KeyTabModel

    var body: some View {
        VStack(spacing: 0) {
            KeyHeader(key: key)
            Hairline()
            if let failure = key.failure, key.loaded != nil {
                FailureBanner(title: "Could not read the key again", failure: failure, retry: key.retry)
                Hairline()
            }
            content
        }
        .background(Palette.surface)
        .sheet(item: Binding { key.export } set: { if $0 == nil { key.export = nil } }) { ExportView(export: $0) }
        .failureAlert($key.alert)
    }

    @ViewBuilder private var content: some View {
        if key.isMissing {
            EmptyState("This key does not exist", message: "It expired, or somebody deleted it.", symbol: "key.slash", actionTitle: "Look again", action: key.retry)
        } else if key.loaded != nil {
            if key.hasElements { KeyElements(key: key) } else { KeyValueContent(key: key) }
        } else if let failure = key.failure {
            ErrorState("Could not read the key", message: failure.message, detail: failure.detail, retry: key.retry)
        } else {
            Delayed { LoadingState("Reading the key…") { workspace.perform(.stop) } }
        }
    }
}

/// The name, the facts and the commands of a key.
private struct KeyHeader: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var key: KeyTabModel

    var body: some View {
        HStack(spacing: Spacing.medium) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                HStack(spacing: Spacing.small) {
                    if key.loaded != nil, key.engine == .redis { KeyTypeBadge(type: key.type).fixedSize() }
                    Text(key.title).font(.system(size: 13, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(key.title)
                }
                HStack(spacing: Spacing.medium) {
                    if key.loaded != nil {
                        Label { ExpiryText(expiry: key.key.expiry, style: .sentence).monospacedDigit() } icon: { Image(systemName: "clock") }.labelIconToTitleSpacing(Spacing.xSmall)
                        ForEach(key.facts, id: \.self) { Text($0) }
                        if key.isReadOnly { Label("Read-only connection", systemImage: "lock").labelIconToTitleSpacing(Spacing.xSmall).help(EditBlocker.safeMode.explanation) }
                    } else {
                        Text(" ")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if key.draft == nil { controls } else { editingControls }
        }
        .padding(.leading, Spacing.medium)
        .padding(.trailing, Spacing.small)
        .frame(height: 52)
        .background(Palette.surfaceBar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Key")
    }

    private var controls: some View {
        HStack(spacing: 2) {
            if key.text != nil {
                SegmentedNavigator("Show the value as", selection: $key.showsBytes, items: [(false, "Value"), (true, "Hex")]).controlSize(.small).fixedSize().padding(.trailing, Spacing.xSmall)
            }
            if !key.isReadOnly, key.loaded != nil {
                switch key.type {
                case .string: CommandButton(.edit).help(key.valueBlocker ?? WorkspaceCommand.edit.tooltip(title: "Edit value"))
                case .hash:
                    CommandButton(.addRow)
                    CommandButton(.edit)
                    CommandButton(.deleteRows).labelStyle(FieldDeleteLabel()).accessibilityLabel("Delete field…")
                default: EmptyView()
                }
                if key.type == .string || key.type == .hash { Hairline(axis: .vertical).frame(height: 14).padding(.horizontal, Spacing.xSmall) }
                CommandButton(.setExpiration)
                if key.engine == .redis { CommandButton(.renameKey) }
                CommandButton(.deleteKey)
            }
            if key.hasElements { CommandButton(.export) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bar)
        .fixedSize()
    }

    private var editingControls: some View {
        HStack(spacing: Spacing.small) {
            if key.isJSON { Button(key.isDraftCompact ? "Format" : "Compact", action: key.reformat).help(key.isDraftCompact ? "Puts each field in its own line" : "Removes the spaces that mean nothing").padding(.trailing, Spacing.small) }
            Button("Cancel") { workspace.perform(.discardChanges) }.keyboardShortcut(.cancelAction)
            Button("Save…") { workspace.perform(.saveChanges) }.buttonStyle(.borderedProminent).disabled(!workspace.canPerform(.saveChanges)).help(WorkspaceCommand.saveChanges.tooltip(title: "Save value"))
        }
        .controlSize(.small)
        .fixedSize()
    }
}

/// Next to the trash of the key, the one of a field needs another shape.
private struct FieldDeleteLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { Image(systemName: "minus") }
}

extension KeyTabModel {
    /// `5 fields`, `226 B`, `listpack`
    var facts: [String] {
        let elements = hasElements ? elementCount.counted(type.elementNoun) : nil
        return [elements, key.info.sizeBytes.map { engine == .redis ? "\($0.sizeText) in memory" : $0.sizeText }, loaded?.attributes["encoding"]].compactMap(\.self)
    }
}

// MARK: - One value

private struct KeyValueContent: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var key: KeyTabModel

    var body: some View {
        if key.draft != nil {
            editor
        } else if let value = key.value {
            VStack(spacing: 0) {
                notices
                if key.showsBytes, let data = key.text.map({ Data($0.utf8) }) {
                    PlainTextEditor(text: .constant(HexText.dump(data)), label: "Bytes", isEditable: false)
                    if data.count > HexText.maximumBytes { note("Only the first \(HexText.maximumBytes.sizeText) are shown as bytes.", symbol: "scissors") }
                } else if value == .text("") {
                    EmptyState("Empty text", message: "The key exists, and its value has no characters.", symbol: "character.cursor.ibeam")
                } else {
                    ValueViewer(value)
                }
            }
        } else {
            EmptyState("No preview", message: key.loaded?.content.notices.first ?? "Use the console to read this type of key.", symbol: "eye.slash", actionTitle: "New query") { workspace.perform(.newQuery) }
        }
    }

    @ViewBuilder private var notices: some View {
        ForEach(key.loaded?.content.notices ?? [], id: \.self) { note($0, symbol: "scissors") }
        if !key.isReadOnly, let blocker = key.valueBlocker { note(blocker, symbol: "lock") }
    }

    private func note(_ text: String, symbol: String) -> some View {
        VStack(spacing: 0) {
            Label(text, systemImage: symbol)
                .font(.system(size: 11.5))
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.medium)
                .padding(.vertical, 6)
            Hairline()
        }
        .background(Palette.surfaceBar)
    }

    @ViewBuilder private var editor: some View {
        let text = Binding { key.draft ?? "" } set: { new in if key.draft != nil { key.draft = new } }
        if key.isJSON {
            let settings = workspace.context.services.settings
            QueryEditor(text: text, selection: $key.draftSelection, language: .mongo, style: EditorStyle(fontName: settings.editorFontName, fontSize: settings.editorFontSize, tabWidth: 2), isFocusedOnAppear: true)
        } else {
            PlainTextEditor(text: text, label: "Value", isFocusedOnAppear: true)
        }
    }
}

// MARK: - Many elements

private struct KeyElements: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var key: KeyTabModel

    var body: some View {
        VStack(spacing: 0) {
            DataGrid("\(key.type.elementNoun.plural.sentenceCased) of \(key.title)", content: key.content, selection: $key.selection, layout: $key.layout, actions: actions)
                .overlay { if key.content.rows.isEmpty { EmptyState("No \(key.type.elementNoun.plural)", symbol: "tray").background(Palette.surface).padding(.top, Metrics.barHeight) } }
            if key.isCut {
                Hairline()
                more
            }
        }
    }

    private var more: some View {
        PartialRowsBar(text: "Only the first \(key.content.rows.count.formatted()) of \(key.elementCount.formatted()) \(key.type.elementNoun.plural) are shown.") {
            if key.isLoading {
                ProgressView().controlSize(.mini)
            } else if let limit = key.nextLimit {
                Button("Show up to \(limit.formatted())", action: key.loadMore).controlSize(.small)
            } else {
                Text("Use the console to read the others.").foregroundStyle(Palette.textSecondary)
            }
        }
    }

    private var actions: GridActions {
        var actions = GridActions(menu: { _ in menu })
        if key.canEditFields {
            actions.commit = { try key.propose($1, at: $0) }
            actions.deleteRows = { _ in workspace.perform(.deleteRows) }
        }
        return actions
    }

    private var menu: [GridMenuItem] { workspace.rowMenu([.edit, .deleteRows, .export]) }
}

// MARK: - Inspector

/// The selected element, or what the server says about the key.
struct KeyInspector: View {
    let key: KeyTabModel
    let clipboard: any Clipboard

    var body: some View {
        if let row = key.inspectedRow {
            RowInspector(row: row, focusedField: key.selection.cell?.column, noun: key.type.elementNoun.singular.sentenceCased, drafts: key.drafts, clipboard: clipboard)
        } else if let loaded = key.loaded {
            VStack(spacing: 0) {
                Text("Key").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                    .padding(.horizontal, Spacing.medium)
                    .padding(.vertical, 7)
                    .background(Palette.surfaceBar)
                Hairline()
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        row("Name", key.title)
                        row("Type", loaded.attributes["type"] ?? key.type.noun.sentenceCased)
                        ExpiryRow(expiry: key.key.expiry)
                        if key.hasElements { row(key.type.elementNoun.plural.sentenceCased, key.elementCount.formatted()) }
                        row(key.engine == .redis ? "Memory" : "Size", key.key.info.sizeBytes.map { "\($0.sizeText)\($0 >= 1_024 ? " (\($0.formatted()) bytes)" : "")" })
                        // The rest is already above, in better words.
                        ForEach(loaded.attributes.filter { !["type", "ttl"].contains($0.key) }.sorted { $0.key < $1.key }, id: \.key) { row($0.key == "cas" ? "CAS" : $0.key.sentenceCased, $0.value) }
                    }
                    .padding(Spacing.medium)
                }
            }
            .background(Palette.surface)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Inspector")
        } else {
            NothingToInspect()
        }
    }

    private func row(_ label: String, _ value: String?) -> some View { KeyValueRow(label, value: value, labelWidth: Self.labelWidth) }
    fileprivate static let labelWidth: CGFloat = 80
}

private struct ExpiryRow: View {
    let expiry: Expiry

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { time in KeyValueRow("Expires", value: text(at: time.date), labelWidth: KeyInspector.labelWidth) }
    }

    private func text(at now: Date) -> String {
        guard case .at(let date) = expiry, let left = expiry.remaining(at: now) else { return expiry == .never ? "Never" : "Unknown" }
        return left == .zero ? "Expired" : "In \(left.remainingText)\n\(date.formatted(date: .abbreviated, time: .standard))"
    }
}
