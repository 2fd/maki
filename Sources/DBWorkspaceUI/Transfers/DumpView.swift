import DBCore
import DBDesign
import SwiftUI

/// The sheet before a dump: what goes to the file, and in which format (DMP-1, DMP-2).
struct DumpView: View {
    @Bindable var draft: DumpDraft
    let clipboard: any Clipboard
    let cancel: () -> Void

    private var parts: String { draft.connection.engine.objectNoun.plural.lowercased() }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            SheetHeader(title: "Dump “\(draft.connection.databaseLabel(draft.database).revealed(to: 100))”", connection: draft.connection, database: draft.database)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.medium, verticalSpacing: Spacing.medium) {
                if draft.hasParts {
                    row("What") {
                        VStack(alignment: .leading, spacing: Spacing.small) {
                            Picker("What", selection: $draft.scope) {
                                Text("The whole database").tag(DumpDraft.Scope.database)
                                Text("Only some \(parts)").tag(DumpDraft.Scope.objects)
                            }
                            .pickerStyle(.radioGroup)
                            .labelsHidden()
                            if draft.scope == .objects { ObjectChecklist(draft: draft) }
                        }
                    }
                    row("Content") {
                        Picker("Content", selection: $draft.content) { ForEach(DumpContent.allCases, id: \.self) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                } else {
                    row("What") { Text("All the keys of the database") }
                }
                row("Format") {
                    VStack(alignment: .leading, spacing: 6) {
                        if draft.formats.count > 1 {
                            Picker("Format", selection: $draft.format) { ForEach(draft.formats, id: \.self) { Text(verbatim: "\($0.title) (.\($0.fileExtension))").tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        } else {
                            Text(verbatim: "\(draft.format.title) (.\(draft.format.fileExtension))")
                        }
                        Text(draft.format.explanation(for: draft.connection.engine)).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
                        if let limit = draft.knownLimit { Text(limit).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
            .font(.system(size: 13))
            if let problem = draft.toolProblem {
                MissingToolNote(problem: problem, isChecking: draft.tools.isChecking, clipboard: clipboard, checkAgain: draft.checkTools)
            }
            HStack(spacing: Spacing.small) {
                if let problem = draft.problem { SheetNote(text: problem, symbol: "exclamationmark.circle", color: Palette.danger) }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                // Without the tool there is nothing to save, and the note above says what to do.
                if draft.toolProblem == nil { Button("Save dump…", action: draft.save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction) }
            }
        }
        .sheetLayout(width: 540, maximumHeight: 660)
    }

    private func row(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow {
            Text(title).fixedSize().foregroundStyle(Palette.textSecondary).gridColumnAlignment(.trailing).accessibilityHidden(true)
            content()
        }
    }
}

/// The tables, views or collections to copy.
private struct ObjectChecklist: View {
    @Bindable var draft: DumpDraft

    private var noun: String { draft.connection.engine.objectNoun.plural.lowercased() }

    var body: some View {
        let found = draft.found
        VStack(alignment: .leading, spacing: Spacing.small) {
            SearchField(text: $draft.search, prompt: "Filter \(noun)").disabled(draft.objects.isEmpty)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(found) { object in row(object) }
                }
                .padding(.vertical, Spacing.xSmall)
            }
            .overlay { if found.isEmpty { placeholder } }
            .frame(height: 168)
            .sheetBox()
            .accessibilityElement(children: .contain)
            .accessibilityLabel(draft.connection.engine.objectNoun.plural)
            HStack(spacing: Spacing.medium) {
                Text("\(draft.chosen.count.formatted()) of \(max(draft.objects.count, draft.chosen.count).formatted()) selected").monospacedDigit().foregroundStyle(Palette.textSecondary)
                if draft.isLoadingObjects { ProgressView().controlSize(.mini) }
                Spacer()
                Button(draft.search.isEmpty ? "Select all" : "Select matches") { draft.chosen.formUnion(found.map(\.ref)) }.disabled(found.allSatisfy { draft.chosen.contains($0.ref) })
                Button("Select none") { draft.chosen = [] }.disabled(draft.chosen.isEmpty)
            }
            .font(.system(size: 12))
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ object: ObjectInfo) -> some View {
        Toggle(isOn: Binding { draft.chosen.contains(object.ref) } set: { draft.choose(object.ref, $0) }) {
            HStack(spacing: 6) {
                Image(systemName: object.ref.kind.symbol).foregroundStyle(Palette.textSecondary).frame(width: 16)
                Text(draft.title(of: object.ref).revealed(to: 200)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: Spacing.xSmall)
                if let rows = object.rowsText { Text(rows).font(.system(size: 11).monospacedDigit()).foregroundStyle(Palette.textSecondary) }
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .toggleStyle(.checkbox)
        .font(.system(size: 12.5))
        .padding(.horizontal, 10)
        .frame(height: Metrics.rowHeight)
        .help(object.ref.qualifiedName.revealed(to: 300))
        .accessibilityLabel("\(draft.title(of: object.ref).revealed(to: 200)), \(object.ref.kind.noun)")
    }

    @ViewBuilder private var placeholder: some View {
        if draft.isLoadingObjects {
            Text("Loading \(noun)…").foregroundStyle(Palette.textSecondary)
        } else if draft.objects.isEmpty, let failure = draft.listFailure {
            Text("The \(noun) could not be listed. \(failure.message.revealed(to: 300))").foregroundStyle(Palette.textSecondary).multilineTextAlignment(.center).padding(Spacing.medium)
        } else {
            Text(draft.objects.isEmpty ? "The list of \(noun) is empty." : "No name matches “\(draft.search)”.").foregroundStyle(Palette.textSecondary)
        }
    }
}
