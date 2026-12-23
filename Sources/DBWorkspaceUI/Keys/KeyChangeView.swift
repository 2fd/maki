import DBCore
import DBDesign
import SwiftUI

/// The sheet before a change to a key (KV-2, KV-3). It always says the whole name of the key.
struct KeyChangeView: View {
    @Bindable var change: KeyChange
    @FocusState private var focus: Field?

    private enum Field { case name, amount }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            SheetHeader(title: change.title, connection: change.connection, database: change.database) { Text(change.summary).monospacedDigit() }
            fields.disabled(change.phase == .saving)
            if let failure {
                SheetFailure(title: change.failureTitle, failure: failure)
            } else {
                notes
            }
            HStack(spacing: Spacing.small) { buttons }
        }
        .sheetLayout(width: change.isWide ? 560 : 440)
        .interactiveDismissDisabled(change.phase == .saving)
        .task { focus = change.kind == .expiration ? .amount : .name }
    }

    private var failure: Failure? { if case .failed(let failure) = change.phase { failure } else { nil } }

    // MARK: Fields

    @ViewBuilder private var fields: some View {
        switch change.kind {
        case .value(let new, _): SheetField(title: "New value") { valueBox(.constant(new), isEditable: false) }
        case .field: SheetField(title: "Value") { valueBox($change.fieldValue, isFocused: true) }
        case .newField:
            SheetField(title: "Field") { nameField("Field") }
            SheetField(title: "Value") { valueBox($change.fieldValue) }
        case .expiration: expiration
        case .rename: SheetField(title: "New name") { nameField("New name") }
        case .deleteField, .delete: EmptyView()
        }
    }

    @ViewBuilder private func nameField(_ title: String) -> some View {
        TextField(title, text: $change.name)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(Typography.dataFont)
            .autocorrectionDisabled()
            .focused($focus, equals: .name)
            .accessibilityLabel(title)
            .onSubmit { if !change.needsCommandKey { change.submit() } }
        problem
    }

    @ViewBuilder private var problem: some View {
        if let problem = change.problem { SheetNote(text: problem, symbol: "exclamationmark.circle", color: Palette.danger) }
    }

    private func valueBox(_ text: Binding<String>, isEditable: Bool = true, isFocused: Bool = false) -> some View {
        PlainTextEditor(text: text, label: "Value", isEditable: isEditable, isFocusedOnAppear: isFocused)
            .frame(height: 132)
            .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
            .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(isEditable ? Palette.outline : Palette.separator) }
    }

    private var expiration: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Picker("Expiration", selection: $change.expires) {
                Text("Never").tag(false)
                Text("After this time:").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            HStack(spacing: Spacing.small) {
                TextField("Time", text: $change.amount)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 96)
                    .focused($focus, equals: .amount)
                    .accessibilityLabel("Time until it expires")
                    .onSubmit { if !change.needsCommandKey { change.submit() } }
                Picker("Unit", selection: $change.unit) { ForEach(KeyChange.Unit.allCases, id: \.self) { Text($0.title).tag($0) } }.labelsHidden().fixedSize()
                Text("from now").foregroundStyle(Palette.textSecondary)
            }
            // Under the option that it belongs to.
            .padding(.leading, 20)
            .disabled(!change.expires)
            problem
        }
    }

    // MARK: Notes and buttons

    private var notes: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            if let consequence = change.consequence { Text(consequence).font(.system(size: 12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true) }
            ForEach(change.warnings, id: \.self) { SheetNote.warning($0) }
            GateNotes(gate: change.gate)
        }
    }

    @ViewBuilder private var buttons: some View {
        if change.phase == .saving {
            ProgressView().controlSize(.small)
            Text("Saving…").foregroundStyle(Palette.textSecondary)
            Spacer()
            Button("Stop", action: change.cancel).keyboardShortcut(.cancelAction)
        } else {
            Spacer()
            Button(failure == nil ? "Cancel" : "Close", action: change.cancel).keyboardShortcut(.cancelAction)
            Button(failure == nil ? change.actionTitle : "Try again", role: change.isDestructive ? .destructive : nil, action: change.submit)
                .buttonStyle(.borderedProminent)
                .tint(change.isDestructive ? Palette.danger.color : nil)
                .keyboardShortcut(change.needsCommandKey ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
                .help(change.needsCommandKey ? "⌘↩" : "")
                .disabled(!change.canSubmit)
        }
    }
}

// MARK: - Words

extension KeyChange {
    /// One Return too many must neither delete anything nor write where the connection asks first.
    var needsCommandKey: Bool { isDestructive || gate != .allowed }
    var isWide: Bool {
        switch kind {
        case .value, .field, .newField: true
        case .deleteField, .expiration, .rename, .delete: false
        }
    }

    var title: String {
        switch kind {
        case .value: "Save the value of “\(key.name)”?"
        case .field(let name, _): "Save the field “\(name.displayText ?? "")” of “\(key.name)”?"
        case .newField: "Add a field to “\(key.name)”"
        case .deleteField(let name): "Delete the field “\(name.displayText ?? "")” of “\(key.name)”?"
        case .expiration: "Set the expiration of “\(key.name)”"
        case .rename: "Rename “\(key.name)”"
        case .delete: "Delete “\(key.name)”?"
        }
    }

    /// The size of what changes.
    var summary: String {
        switch kind {
        case .value(let new, let old): "\((old.keyBytes?.count ?? 0).sizeText) → \(new.utf8.count.sizeText)"
        case .delete: connection.engine == .redis ? key.info.type.noun.sentenceCased : ""
        case .expiration: ExpiryText.text(key.expiry, .sentence, at: .now)
        case .field, .newField, .deleteField, .rename: ""
        }
    }

    var consequence: String? {
        switch kind {
        case .value: key.expiry == .unknown ? nil : "The expiration stays the same."
        case .deleteField: "The other fields stay. This cannot be undone."
        case .rename: "If there is another key with that name, nothing changes."
        case .delete: "The key and its value are deleted now. This cannot be undone."
        case .field, .newField, .expiration: nil
        }
    }

    var warnings: [String] {
        guard case .value(let new, let old) = kind else { return [] }
        var warnings: [String] = []
        if key.expiry == .unknown { warnings.append("This server does not say when a key expires. After saving, it will not expire.") }
        if case .text(let old) = old, JSONText.isJSON(old), !JSONText.isJSON(new) { warnings.append("The value was valid JSON, and the new one is not.") }
        return warnings
    }

    var actionTitle: String {
        switch kind {
        case .value: "Save value"
        case .field: "Save field"
        case .newField: "Add field"
        case .deleteField: "Delete field"
        case .expiration: "Set expiration"
        case .rename: "Rename key"
        case .delete: "Delete key"
        }
    }

    var failureTitle: String {
        switch kind {
        case .deleteField, .delete: "Nothing was deleted"
        case .value, .field, .newField, .expiration, .rename: "The change was not saved"
        }
    }
}

extension KeyChange.Unit {
    var title: String {
        switch self {
        case .seconds: "seconds"
        case .minutes: "minutes"
        case .hours: "hours"
        case .days: "days"
        }
    }
}
