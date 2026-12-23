import DBCore
import DBDesign
import SwiftUI

/// How a dump or a restore ended: what it did, what it left out and where the file is (DMP-4, DMP-9, DMP-12).
struct TransferResultView: View {
    let transfer: Transfer
    let showInFinder: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            SheetHeader(title: transfer.title, connection: transfer.connection, database: transfer.database)
            if case .failed(let failure) = transfer.phase {
                SheetFailure(title: "Why it failed",
                             failure: Failure(failure.message.revealed(to: 4_000), detail: failure.detail?.revealed(to: 4_000), isOutcomeUnknown: failure.isOutcomeUnknown))
            }
            if let consequence = transfer.consequence {
                Text(consequence).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(transfer.results, id: \.label) { KeyValueRow($0.label, value: $0.value, labelWidth: 80) }
                KeyValueRow(transfer.fileLabel, value: transfer.url.path(percentEncoded: false).revealed(to: 1_000), labelWidth: 80)
            }
            if !transfer.warnings.isEmpty {
                WarningList(title: transfer.isRestore ? "What was not restored as it was" : "What the file does not have, or may not have", warnings: transfer.warnings, maximumHeight: 200)
            }
            if let note = transfer.staleNote { SheetNote.warning(note) }
            HStack(spacing: Spacing.small) {
                if transfer.hasFile { Button("Show in Finder", action: showInFinder) }
                Spacer()
                Button("Done", action: close).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .sheetLayout(width: 520)
    }
}
