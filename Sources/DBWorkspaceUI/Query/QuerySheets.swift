import DBCore
import DBDesign
import SwiftUI

/// The question before statements that write or destroy: what runs, where, and why it asks (QRY-5).
struct RunConfirmationView: View {
    let confirmation: RunConfirmation
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            SheetHeader(title: confirmation.title, connection: confirmation.connection, database: confirmation.database)
            VStack(alignment: .leading, spacing: Spacing.small) {
                if let note = confirmation.selectionNote { Text(note).font(.system(size: 12)).foregroundStyle(Palette.textSecondary) }
                StatementView(confirmation.text)
            }
            VStack(alignment: .leading, spacing: Spacing.xSmall) { ForEach(confirmation.reasons, id: \.self) { SheetNote.warning($0) } }
            HStack(spacing: Spacing.small) {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                // One Return too many must not run it.
                Button(confirmation.run.statements.count == 1 ? "Run" : "Run \(confirmation.run.statements.count.formatted()) statements", action: confirm)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("⌘↩")
            }
        }
        .sheetLayout(width: 600)
    }
}

/// Asks for the name of a query.
struct QueryNamingView: View {
    @Bindable var naming: QueryNaming
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            Text(naming.purpose == .save ? "Save query" : "Rename query").font(.system(size: 15, weight: .semibold))
            SheetField(title: "Name") {
                TextField("Name", text: $naming.name).textFieldStyle(.roundedBorder).labelsHidden().focused($isFocused).onSubmit(naming.submit)
                if let failure = naming.failure {
                    SheetNote(text: failure.message, symbol: "exclamationmark.triangle", color: Palette.danger)
                }
            }
            HStack(spacing: Spacing.small) {
                Spacer()
                Button("Cancel", action: naming.cancel).keyboardShortcut(.cancelAction)
                Button(naming.purpose == .save ? "Save" : "Rename", action: naming.submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .sheetLayout(width: 380)
        .onAppear { isFocused = true }
    }
}
