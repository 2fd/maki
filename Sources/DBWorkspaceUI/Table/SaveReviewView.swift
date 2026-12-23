import DBCore
import DBDesign
import SwiftUI

/// The sheet of ⌘S: where the changes go, the statements that will run and what to do if they fail (DAT-4, DAT-5).
struct SaveReviewView: View {
    let review: SaveReview
    let table: TableTabModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            SheetHeader(title: "Save \(changes) to “\(table.title)”?", connection: review.connection, database: review.database) { Text(review.summary.text).monospacedDigit() }
            StatementView(review.text)
            if let failure { SheetFailure(title: "Could not save the changes", failure: failure) } else { notes }
            HStack(spacing: Spacing.small) { buttons }
        }
        .sheetLayout(width: 640)
        .interactiveDismissDisabled(review.isSaving)
    }

    private var failure: Failure? { if case .failed(let failure) = review.phase { failure } else { nil } }
    private var changes: String { review.summary.total == 1 ? "1 change" : "\(review.summary.total.formatted()) changes" }

    private var transactionNote: String {
        switch review.connection.engine {
        case .sqlite where review.connection.serviceKind == .d1: "D1 saves all the statements together. If one does not change exactly one row, nothing is saved."
        case .postgres, .mysql, .sqlite: "The statements run in one transaction. If one does not change exactly one row, nothing is saved."
        case .bigquery, .redis, .memcached, .mongodb:
            "The statements run in one transaction if the server has them. If not, they run in order, and the first failure stops the rest."
        }
    }

    @ViewBuilder private var notes: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            GateNotes(gate: review.gate)
            Text(transactionNote).foregroundStyle(Palette.textSecondary)
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var buttons: some View {
        if review.isSaving {
            ProgressView().controlSize(.small)
            Text("Saving…").foregroundStyle(Palette.textSecondary)
            Spacer()
            Button("Stop") { review.stop() }.keyboardShortcut(.cancelAction)
        } else if let failure {
            if !failure.isOutcomeUnknown { Button("Discard and reload", role: .destructive) { table.discardAndReload() } }
            Spacer()
            Button(failure.isOutcomeUnknown ? "Keep changes" : "Close") { table.cancelReview() }.keyboardShortcut(.cancelAction)
            if failure.isOutcomeUnknown {
                Button("Discard and reload") { table.discardAndReload() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Try again") { review.save() }.keyboardShortcut(.defaultAction)
            }
        } else {
            Spacer()
            Button("Cancel") { table.cancelReview() }.keyboardShortcut(.cancelAction)
            // In the connections that ask, one Return too many must not save.
            Button("Save \(changes)") { review.save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(review.gate == .allowed ? .defaultAction : KeyboardShortcut(.return, modifiers: .command))
                .help(review.gate == .allowed ? "" : "⌘↩")
                .disabled(!review.canSave)
        }
    }
}

extension StagedRows.Summary {
    /// `2 added · 1 edited · 1 deleted`
    var text: String {
        [(inserted, "added"), (updated, "edited"), (deleted, "deleted")].filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }.joined(separator: " · ")
    }
}

/// Asks before losing changes, for `WorkspaceView`.
struct DiscardPromptButtons: View {
    let prompt: DiscardPrompt

    var body: some View {
        if let save = prompt.save { Button("Save changes…", action: save).keyboardShortcut(.defaultAction) }
        Button(prompt.discardTitle, role: .destructive, action: prompt.discard)
        Button("Cancel", role: .cancel) {}
    }
}
