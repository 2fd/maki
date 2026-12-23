import DBCore
import DBDesign
import SwiftUI

/// The field that fills in the rest of the form (CON-1), and what the parser wants the user to check.
struct PasteSection: View {
    let model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        switch model.paste {
        case .applied(let notes):
            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack {
                    Label("Filled in from \(model.pasteSource)", systemImage: Tone.success.symbol)
                        .foregroundStyle(Palette.success)
                    Spacer()
                    Button("Paste another", action: model.pasteAnother).controlSize(.small)
                }
                .font(.system(size: 13))
                if model.alternatives.count > 1 { alternatives }
                if !model.fields.server.parameterProblems.isEmpty { unresolved }
                ForEach(notes, id: \.self) { InlineMessage($0, tone: .warning, isQuiet: true) }
            }
        case .none, .failed:
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(model.isNew ? "Paste a connection string or drop a file to fill in the form" : "Paste a connection string or drop a file to replace the settings of the server")
                    .foregroundStyle(Palette.textSecondary)
                    .font(.system(size: 13))
                    .accessibilityHidden(true)
                field
                    .font(Typography.dataFont)
                    .focused(focus, equals: .connectionString)
                    .onSubmit(model.finishPasteText)
                if case .failed(let reason) = model.paste { InlineMessage(reason, tone: .danger) }
            }
        }
    }

    /// They are far below, and the connection does not work without them (SVC-2).
    private var unresolved: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            InlineMessage(ServerFields.unresolvedParameters, tone: .warning, isQuiet: true)
            Button("Show") { model.focusRequest = .parameters }.controlSize(.small).accessibilityLabel("Show the marked parameters")
        }
    }

    private var alternatives: some View {
        Picker("The file has \(model.alternatives.count) databases", selection: Binding(get: { model.alternative }, set: { model.chooseAlternative($0) })) {
            ForEach(Array(model.alternatives.enumerated()), id: \.offset) { index, connection in Text(connection.name).tag(index) }
        }
        .fixedSize()
        .font(.system(size: 13))
    }

    @ViewBuilder private var field: some View {
        @Bindable var model = model
        let text = Binding(get: { model.pasteText }, set: { model.editPasteText($0) })
        if case .failed = model.paste, !model.pasteText.isEmpty {
            SecretField(label: "Connection string", text: text, isVisible: $model.isPasteTextVisible)
        } else {
            RowTextField("Connection string", text: text, prompt: model.kind.example)
        }
    }
}

extension ServiceKind {
    /// What people usually have at hand for each one.
    fileprivate var example: String {
        switch self {
        case .postgres: "postgres://user:password@host:5432/database"
        case .mysql: "mysql://user:password@host:3306/database"
        case .sqlite: "/Users/me/database.sqlite"
        case .d1: "CLOUDFLARE_ACCOUNT_ID=… CLOUDFLARE_DATABASE_ID=…"
        case .turso: "libsql://database-org.turso.io?authToken=…"
        case .bigquery: "bigquery://project/dataset"
        case .redis: "redis://user:password@host:6379/0"
        case .memcached: "memcached://host:11211"
        case .mongodb: "mongodb+srv://user:password@host/database"
        }
    }
}
