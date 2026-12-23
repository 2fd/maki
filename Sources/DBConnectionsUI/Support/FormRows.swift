import DBDesign
import SwiftUI

/// A group of fields under a title.
struct FormSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label, its control, and what is wrong with the value. Labels line up in a column.
struct FormRow<Content: View>: View {
    static var labelWidth: CGFloat { 112 }

    let label: String
    let hint: String?
    let problems: [String]
    let isMissing: Bool
    let content: Content

    /// - Parameter isMissing: the pasted text left it out.
    init(_ label: String, hint: String? = nil, problems: [String?] = [], isMissing: Bool = false, @ViewBuilder content: () -> Content) {
        self.label = label
        self.hint = hint
        self.problems = problems.compactMap(\.self)
        self.isMissing = isMissing
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
            Text(label)
                .foregroundStyle(Palette.textSecondary)
                .frame(width: Self.labelWidth, alignment: .leading)
                // The control has the same label.
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                content
                ForEach(problems, id: \.self) { InlineMessage($0, tone: .danger) }
                if isMissing, problems.isEmpty { InlineMessage("Still missing", tone: .warning) }
                if let hint { HintText(hint) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13))
    }
}

/// Small supporting text under a control.
struct HintText: View {
    private let text: String
    init(_ text: String) { self.text = text }

    var body: some View { Text(text).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true) }
}

/// The row of one field of the form, where the form can scroll to.
struct FieldRow<Content: View>: View {
    let label: String
    let field: FormField
    let model: ConnectionFormModel
    let hint: String?
    let content: Content

    init(_ label: String, _ field: FormField, of model: ConnectionFormModel, hint: String? = nil, @ViewBuilder content: () -> Content) {
        self.label = label
        self.field = field
        self.model = model
        self.hint = hint
        self.content = content()
    }

    var body: some View {
        FormRow(label, hint: hint, problems: [model.problems[field]], isMissing: model.missingFields.contains(field)) { content }.id(field)
    }
}

/// The most usual row: one text.
struct TextRow: View {
    let label: String
    let field: FormField
    let model: ConnectionFormModel
    @Binding var text: String
    var prompt = ""
    var hint: String?
    var width: CGFloat = .infinity
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        FieldRow(label, field, of: model, hint: hint) {
            RowTextField(label, text: $text, prompt: prompt).focused(focus, equals: field).frame(maxWidth: width, alignment: .leading)
        }
    }
}

/// A password, a token or a key.
struct SecretRow: View {
    let label: String
    let field: FormField
    @Bindable var model: ConnectionFormModel
    @Binding var text: String
    var hint: String?
    var focus: FocusState<FormField?>.Binding

    var body: some View {
        FieldRow(label, field, of: model, hint: hint) {
            SecretField(label: label, text: $text, isVisible: Binding(get: { model.visibleSecrets.contains(field) }, set: {
                if $0 { model.visibleSecrets.insert(field) } else { model.visibleSecrets.remove(field) }
            }))
            .focused(focus, equals: field)
        }
    }
}

extension View {
    /// For controls whose text is not on the line of the label.
    func centeredOnLabel() -> some View { alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 } }
}

/// One sentence with the symbol of its tone, next to what it talks about.
struct InlineMessage: View {
    private let text: String
    private let tone: Tone
    private let symbol: String
    private let isQuiet: Bool

    /// - Parameter isQuiet: colours only the symbol, for longer texts.
    init(_ text: String, tone: Tone, symbol: String? = nil, isQuiet: Bool = false) {
        self.text = text
        self.tone = tone
        self.symbol = symbol ?? tone.symbol
        self.isQuiet = isQuiet
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xSmall) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tone.color).accessibilityHidden(true)
            Text(text).font(.system(size: 11)).foregroundStyle(isQuiet ? Palette.text : tone.color).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Bullets, unless the user asks to see the text (CON-9).
struct SecretField: View {
    let label: String
    @Binding var text: String
    @Binding var isVisible: Bool

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            if isVisible {
                RowTextField(label, text: $text)
            } else {
                SecureField(label, text: $text, prompt: Text("")).textFieldStyle(.roundedBorder).labelsHidden().accessibilityLabel(label)
            }
            Button(isVisible ? "Hide \(label.lowercased())" : "Show \(label.lowercased())", systemImage: isVisible ? "eye.slash" : "eye") { isVisible.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(width: 24, height: 24)
                .help(isVisible ? "Hide \(label.lowercased())" : "Show \(label.lowercased())")
        }
    }
}

/// A text field of a row. Its label is only for VoiceOver, because the row already shows one.
struct RowTextField: View {
    private let label: String
    @Binding private var text: String
    private let prompt: String

    init(_ label: String, text: Binding<String>, prompt: String = "") {
        self.label = label
        _text = text
        self.prompt = prompt
    }

    var body: some View {
        TextField(label, text: $text, prompt: Text(prompt))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .accessibilityLabel(label)
            // These are names, addresses and secrets, not prose.
            .autocorrectionDisabled()
            .writingToolsBehavior(.disabled)
    }
}

/// Something to run or to write elsewhere, with a button that copies it.
struct CommandText: View {
    let text: String
    let copy: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Palette.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Copy command", systemImage: "document.on.document") { copy(text) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy command")
        }
        .padding(Spacing.small)
        .background(Palette.surfaceAlternate, in: .rect(cornerRadius: Metrics.cornerRadius))
    }
}
