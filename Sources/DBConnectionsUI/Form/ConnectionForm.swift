import DBCore
import DBDesign
import SwiftUI

/// The form for new and saved connections (CON-5). `ConnectionsView` shows it as a sheet.
public struct ConnectionForm: View {
    @Bindable private var model: ConnectionFormModel
    @FocusState private var focus: FormField?

    public init(_ model: ConnectionFormModel) { self.model = model }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.large) {
                        GeneralFields(model: model, focus: $focus)
                        Divider()
                        TransportFields(model: model, focus: $focus)
                        Divider()
                        AgentFields(model: model, focus: $focus)
                    }
                    .padding(Spacing.large)
                }
                .onChange(of: model.focusRequest, initial: true) { _, field in
                    guard let field else { return }
                    model.focusRequest = nil
                    focus = field
                    if field != .connectionString { withAnimation { scroll.scrollTo(field) } }
                }
            }
            Divider()
            ConnectionFormFooter(model: model)
        }
        .background(PasteShortcut { model.handlePasteShortcut(in: focus, isEditingText: $0) })
        .dropDestination(for: String.self) { texts, _ in
            guard let text = texts.first else { return false }
            model.read(text)
            return true
        }
        .onChange(of: focus) { old, _ in
            if old == .connectionString { model.finishPasteText() }
        }
        .disabled(model.isSaving)
        .frame(width: 600)
        .frame(minHeight: 420, idealHeight: 720)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            Text(model.isNew ? "New connection" : "Edit connection")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            PasteSection(model: model, focus: $focus)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.large)
    }
}

/// The field that fills in the rest of the form (CON-1), and what the parser wants the user to check.
private struct PasteSection: View {
    let model: ConnectionFormModel
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        switch model.paste {
        case .applied(let notes):
            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack {
                    Label("Filled in from the connection string", systemImage: Tone.success.symbol)
                        .foregroundStyle(Palette.success)
                    Spacer()
                    Button("Paste another", action: model.pasteAnother).controlSize(.small)
                }
                .font(.system(size: 13))
                ForEach(notes, id: \.self) { InlineMessage($0, tone: .warning, isQuiet: true) }
            }
        case .none, .failed:
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(model.isNew ? "Paste a connection string to fill in the form" : "Paste a connection string to replace the settings of the server").foregroundStyle(Palette.textSecondary).font(.system(size: 13)).accessibilityHidden(true)
                field
                    .font(Typography.dataFont)
                    .focused(focus, equals: .connectionString)
                    .onSubmit(model.finishPasteText)
                if case .failed(let reason) = model.paste { InlineMessage(reason, tone: .danger) }
            }
        }
    }

    @ViewBuilder private var field: some View {
        @Bindable var model = model
        let text = Binding(get: { model.pasteText }, set: { model.editPasteText($0) })
        if case .failed = model.paste, !model.pasteText.isEmpty {
            SecretField(label: "Connection string", text: text, isVisible: $model.isPasteTextVisible)
        } else {
            RowTextField("Connection string", text: text, prompt: "postgres://user:password@host:5432/database")
        }
    }
}
