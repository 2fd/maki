import DBDesign
import DBLanguage
import SwiftUI

/// The sheet to write one document (DOC-3). It goes with the other changes that wait, so nothing is sent from here.
struct DocumentEditorView: View {
    @Environment(WorkspaceModel.self) private var workspace
    @Bindable var editor: DocumentEditor
    /// The collection.
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(editor.isNew ? "Add a document to “\(name)”" : "Edit a document of “\(name)”").font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text("It is written as Extended JSON, which keeps the types. ObjectId(\"…\"), ISODate(\"…\") and NumberLong(\"…\") work too.")
                    .font(.system(size: 12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            QueryEditor(text: $editor.text, selection: $editor.selection, language: .mongo, style: style, marker: editor.marker, isFocusedOnAppear: true) { command in
                // The keys that run a query.
                if case .run = command { editor.keep() }
            }
            .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
            .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.outline) }
            .accessibilityLabel("Document")
            notes.frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)
            HStack(spacing: Spacing.small) {
                Text("⌘S saves it later, with the other changes.").font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
                Spacer()
                Button("Cancel", action: editor.cancel).keyboardShortcut(.cancelAction)
                // Return adds a line.
                Button(editor.isNew ? "Add document" : "Change document", action: editor.keep).buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command).help("⌘↩").disabled(!editor.canKeep)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 680, minHeight: 360, idealHeight: 560)
    }

    private var style: EditorStyle {
        let settings = workspace.context.services.settings
        return EditorStyle(fontName: settings.editorFontName, fontSize: settings.editorFontSize, tabWidth: 2)
    }

    @ViewBuilder private var notes: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            if let conflict = editor.conflict { SheetNote(text: conflict, symbol: "exclamationmark.triangle", color: Palette.danger) }
            switch editor.check {
            case .checking: SheetNote(text: "Checking…", symbol: "clock", color: Palette.textSecondary)
            case .invalid(let problem):
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    SheetNote(text: [editor.problemLine.map { "Line \($0.formatted())" }, problem.message].compactMap(\.self).joined(separator: ": "), symbol: "exclamationmark.circle", color: Palette.danger)
                    if problem.position != nil { Button("Show", action: editor.revealProblem).buttonStyle(.link).font(.system(size: 12)) }
                }
            case .valid(let document, let changes):
                if changes.isEmpty {
                    SheetNote(text: "Valid document with \(document.count.counted(("field", "fields"))).", symbol: "checkmark.circle", color: Palette.success)
                } else {
                    SheetNote.warning("\(changes.count == TypeChange.maximumCount ? "Some fields change their type, among them:" : "The type changes:") \(changes.map { "\($0.path) from \($0.old) to \($0.new)" }.joined(separator: ", ")).")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("State of the document")
    }
}
