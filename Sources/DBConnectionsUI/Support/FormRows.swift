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
    static var labelWidth: CGFloat { 104 }

    let label: String
    let hint: String?
    let problems: [String]
    let content: Content

    init(_ label: String, hint: String? = nil, problems: [String?] = [], @ViewBuilder content: () -> Content) {
        self.label = label
        self.hint = hint
        self.problems = problems.compactMap(\.self)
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
                if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 13))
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
    private let isQuiet: Bool

    /// - Parameter isQuiet: colours only the symbol, for longer texts.
    init(_ text: String, tone: Tone, isQuiet: Bool = false) {
        self.text = text
        self.tone = tone
        self.isQuiet = isQuiet
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xSmall) {
            Image(systemName: tone.symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(tone.color).accessibilityHidden(true)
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
