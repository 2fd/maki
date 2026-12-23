import DBCore
import DBDesign
import SwiftUI

/// The sheet before a restore: what the file has, where it goes and what will be lost (DMP-7, DMP-8).
struct RestoreView: View {
    @Bindable var draft: RestoreDraft
    let clipboard: any Clipboard
    let cancel: () -> Void
    @State private var showsObjects = false
    private static let labelWidth: CGFloat = 72

    private var fileName: String { draft.url.lastPathComponent.revealed(to: 100) }
    private var place: String { "“\(draft.databaseTitle.revealed(to: 100))”" }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            switch draft.phase {
            case .reading:
                SheetHeader(title: "Reading “\(fileName)”", connection: draft.connection, database: draft.database)
                VStack(alignment: .leading, spacing: Spacing.small) {
                    ProgressView().progressViewStyle(.linear)
                    Text("Making a private copy and looking at what it has. Nothing is restored yet.").font(.system(size: 12)).foregroundStyle(Palette.textSecondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
            case .unreadable(let failure):
                SheetHeader(title: "“\(fileName)” cannot be restored here", connection: draft.connection, database: draft.database)
                SheetFailure(title: "Nothing was changed", failure: Failure(failure.message.revealed(to: 1_000), detail: failure.detail?.revealed(to: 1_000)))
                HStack {
                    Spacer()
                    Button("Close", action: cancel).keyboardShortcut(.defaultAction)
                }
            case .needsTool:
                SheetHeader(title: "Restore “\(fileName)” into \(place)?", connection: draft.connection, database: draft.database)
                Text("This kind of file cannot be read without a tool that is not on this Mac. Nothing is restored yet.").font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                if let problem = draft.toolProblem { toolNote(problem) }
                HStack {
                    Spacer()
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
            case .ready(let inspection, let copy): ready(inspection, size: copy.size)
            }
        }
        .sheetLayout(width: 540, maximumHeight: 720)
    }

    @ViewBuilder private func ready(_ inspection: DumpInspection, size: Int64) -> some View {
        SheetHeader(title: "Restore “\(fileName)” into \(place)?", connection: draft.connection, database: draft.database) { Text(size.fileSizeText).monospacedDigit() }
        // Only this can be so long that it scrolls: what will happen is always in sight.
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.large) {
                VStack(alignment: .leading, spacing: 0) {
                    KeyValueRow("Format", value: inspection.format.title, labelWidth: Self.labelWidth)
                    KeyValueRow("From", value: origin(of: inspection), labelWidth: Self.labelWidth)
                    contents(of: inspection)
                    // It is what a dump usually does, so it is not one of the warnings.
                    if let replacement = inspection.replacement { KeyValueRow("Effect", value: replacement.revealed(to: 1_000), labelWidth: Self.labelWidth) }
                }
                if !inspection.warnings.isEmpty { WarningList(title: "What to know about this file", warnings: inspection.warnings) }
                options
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .sayingWhenThereIsMore()
        .frame(maxHeight: 360)
        if draft.canConfirm || draft.gate != .allowed || inspection.engine == nil { notes(inspection) }
        if let problem = draft.toolProblem { toolNote(problem) }
        if draft.asksForName, draft.canConfirm { nameField }
        HStack(spacing: Spacing.small) {
            Spacer()
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            // When it cannot be confirmed, a note above says why.
            if draft.canConfirm {
                Button("Restore into \(place)", role: draft.isDestructive ? .destructive : nil, action: draft.confirm)
                    .buttonStyle(.borderedProminent)
                    .tint(draft.isDestructive ? Palette.danger.color : nil)
                    .keyboardShortcut(draft.needsCommandKey ? KeyboardShortcut(.return, modifiers: .command) : .defaultAction)
                    .help(draft.needsCommandKey ? "⌘↩" : "")
            }
        }
    }

    private func toolNote(_ problem: String) -> some View {
        MissingToolNote(problem: problem, isChecking: draft.tools.isChecking, clipboard: clipboard, checkAgain: draft.checkTools)
    }

    /// `PostgreSQL 17.5, database “shop”`
    private func origin(of inspection: DumpInspection) -> String {
        let database = inspection.database.map { "database “\($0.revealed(to: 100))”" }
        let known = [inspection.source?.revealed(to: 100) ?? inspection.engine?.displayName, database].compactMap(\.self)
        return known.isEmpty ? "The file does not say" : known.joined(separator: ", ")
    }

    // MARK: Contents

    @ViewBuilder private func contents(of inspection: DumpInspection) -> some View {
        let engine = draft.connection.engine, count = inspection.objects.count
        let start = inspection.objects.prefix(12).map { $0.revealed(to: 60) }.joined(separator: ", ")
        let text = [count > 0 ? count.counted(engine.partNoun) : nil, inspection.items?.counted(engine.itemNoun)].compactMap(\.self)
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            KeyValueRow("Contents", value: text.isEmpty ? "No list of what it has" : text.joined(separator: ", "), labelWidth: Self.labelWidth).fixedSize()
            Spacer(minLength: Spacing.small)
            // A few names fit under the number.
            if count > 12 || start.count > 140 { Button(showsObjects ? "Hide names" : "Show names") { showsObjects.toggle() }.controlSize(.small) }
        }
        if showsObjects {
            NameList(names: inspection.objects).padding(.top, Spacing.xSmall)
        } else if count > 0 {
            Text(start + (count > 12 ? "…" : ""))
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(2)
                .padding(.leading, Self.labelWidth + Spacing.medium)
        }
    }

    // MARK: Options

    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            if draft.canReplace { option("Replace what already exists", $draft.options.replacesExisting, draft.withoutReplacing) }
            if draft.hasOwnership {
                option("Leave out owners and permissions", $draft.options.skipsOwnership, "They name users that may not exist in this server.")
            }
        }
    }

    private func option(_ title: String, _ isOn: Binding<Bool>, _ explanation: String) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(explanation).font(.system(size: 11)).foregroundStyle(Palette.textSecondary)
            }
        }
    }

    private func notes(_ inspection: DumpInspection) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            GateNotes(gate: draft.gate)
            if inspection.engine == nil { SheetNote.warning("The file does not say which server it is for.") }
            if draft.canConfirm {
                if inspection.format == .sql { info("Every statement of the file runs, not only what is listed here.") }
                if !draft.canReplace { info(draft.effectOnWhatExists) }
                info(undo(after: inspection))
            }
        }
    }

    private func info(_ text: String) -> SheetNote { SheetNote(text: text, symbol: "info.circle", color: Palette.textSecondary) }

    /// What a failure leaves (DMP-9).
    private func undo(after inspection: DumpInspection) -> String {
        let engine = draft.connection.engine
        guard engine == .postgres else { return "\(engine.displayName) cannot undo a restore. If it fails halfway, what it did stays." }
        return inspection.isAllOrNothing(in: engine) ? "It runs in one transaction. If it fails, PostgreSQL undoes it."
            : "If it fails, PostgreSQL undoes it, unless a warning says that a part will stay."
    }

    // MARK: Name

    private var nameField: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Text("This is a production database. To go on, type its name: \(Text(verbatim: draft.databaseTitle.revealed(to: 100)).bold())").font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            TextField("Name of the database", text: $draft.typedName)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(Typography.dataFont)
                .autocorrectionDisabled()
                .accessibilityLabel("Name of the database")
            if draft.isNameWrong { SheetNote(text: "This is not the name of the database.", symbol: "exclamationmark.circle", color: Palette.danger) }
        }
    }
}

/// The names of a file, which can be thousands.
private struct NameList: View {
    let names: [String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(names.indices, id: \.self) { Text(names[$0].revealed(to: 200)).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
            }
            .font(Typography.dataFont)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(CGFloat(names.count) * 18 + 20, 132))
        .sheetBox()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Names in the file")
    }
}
