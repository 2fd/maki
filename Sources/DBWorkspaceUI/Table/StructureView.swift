import DBCore
import DBDesign
import DBLanguage
import SwiftUI

/// Columns, indexes, foreign keys and the definition of a table (DAT-7). Read-only.
struct StructureView: View {
    enum Section: Hashable, CaseIterable { case columns, indexes, foreignKeys, definition }

    let table: TableTabModel
    @State private var section: Section

    init(table: TableTabModel, section: Section = .columns) {
        self.table = table
        _section = State(initialValue: section)
    }

    var body: some View {
        if let structure = table.structure.value {
            VStack(spacing: 0) {
                HStack {
                    SegmentedNavigator("Part of the structure", selection: $section, items: sections.map { ($0, title(of: $0, in: structure)) }).fixedSize()
                    if table.holdsDocuments, section == .columns {
                        Text("Found in a sample of the documents").font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1).help("Collections have no fixed fields: other documents can have more.")
                    }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .paneBar()
                Hairline()
                part(of: structure).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let failure = table.structure.failure {
            ErrorState("Could not load the structure", message: failure.message, detail: failure.detail) { table.perform(.refresh) }
        } else {
            Delayed { LoadingState("Loading the structure…") }
        }
    }

    /// MongoDB has no foreign keys.
    private var sections: [Section] { table.holdsDocuments ? [.columns, .indexes, .definition] : Section.allCases }

    private func title(of section: Section, in structure: ObjectStructure) -> String {
        switch section {
        case .columns: "\(table.holdsDocuments ? "Fields" : "Columns") \(structure.columns.count)"
        case .indexes: "Indexes \(structure.indexes.count)"
        case .foreignKeys: "Foreign keys \(structure.foreignKeys.count)"
        case .definition: "Definition"
        }
    }

    @ViewBuilder private func part(of structure: ObjectStructure) -> some View {
        switch section {
        case .columns: if table.holdsDocuments { FieldList(fields: structure.columns) } else { ColumnList(columns: structure.columns) }
        case .indexes:
            if structure.indexes.isEmpty { EmptyState("No indexes", symbol: "list.number") } else { IndexList(indexes: structure.indexes, columnTitle: table.holdsDocuments ? "Fields" : "Columns") }
        case .foreignKeys:
            if structure.foreignKeys.isEmpty { EmptyState("No foreign keys", symbol: "link") } else { ForeignKeyList(keys: structure.foreignKeys, schema: structure.ref.schema) }
        case .definition:
            if let ddl = structure.ddl { DefinitionView(ddl: ddl, engine: table.context.connection.engine, clipboard: table.context.services.clipboard).id(ddl) } else {
                EmptyState("No definition", message: "The server does not give the statement that creates this \(structure.ref.kind.noun).", symbol: "curlybraces")
            }
        }
    }
}

private struct ColumnList: View {
    let columns: [ColumnInfo]

    var body: some View {
        Table(columns) {
            TableColumn("Name") { ColumnName(column: $0) }.width(min: 100, ideal: 160)
            TableColumn("Type") { column in
                Text(column.typeName).foregroundStyle(Palette.textSecondary).help(column.enumValues.isEmpty ? column.typeName : column.enumValues.joined(separator: ", "))
            }
            .width(min: 80, ideal: 140)
            TableColumn("Nullable") { Text($0.isNullable ? "Yes" : "No").foregroundStyle(Palette.textSecondary) }.width(60)
            TableColumn("Default") { column in
                Text(column.defaultValue ?? (column.isGenerated ? "Generated" : "–")).font(column.defaultValue == nil ? .system(size: 12) : Typography.dataFont)
                    .foregroundStyle(column.defaultValue == nil ? Palette.textSecondary : Palette.text).help(column.defaultValue ?? "")
            }
            .width(min: 80, ideal: 150)
            TableColumn("Comment") { Text($0.comment ?? "").foregroundStyle(Palette.textSecondary).help($0.comment ?? "") }.width(min: 80, ideal: 200)
        }
        .structureStyle()
    }
}

/// What documents have in common, which is much less than what a table says about its columns.
private struct FieldList: View {
    let fields: [ColumnInfo]

    var body: some View {
        Table(fields) {
            TableColumn("Name") { ColumnName(column: $0) }.width(min: 120, ideal: 240)
            TableColumn("Types") { Text($0.typeName).foregroundStyle(Palette.textSecondary).help($0.typeName) }.width(min: 120, ideal: 320)
        }
        .structureStyle()
    }
}

private struct ColumnName: View {
    let column: ColumnInfo

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            Text(column.name).fontWeight(.medium)
            if column.isPrimaryKey { Image(systemName: "key.fill").font(.system(size: 9)).foregroundStyle(Palette.warning).accessibilityLabel("Primary key") }
        }
    }
}

private struct IndexList: View {
    let indexes: [IndexInfo]
    let columnTitle: String

    var body: some View {
        Table(indexes) {
            TableColumn("Name") { Text($0.name).fontWeight(.medium).help($0.name) }.width(min: 120, ideal: 220)
            TableColumn(columnTitle) { Text($0.columns.joined(separator: ", ")).help($0.columns.joined(separator: ", ")) }.width(min: 80, ideal: 160)
            TableColumn("Unique") { Text($0.isPrimary ? "Primary key" : $0.isUnique ? "Yes" : "No").foregroundStyle(Palette.textSecondary) }.width(80)
            TableColumn("Method") { Text($0.method ?? "–").foregroundStyle(Palette.textSecondary) }.width(70)
            TableColumn("Condition") { Text($0.predicate ?? "").font(Typography.dataFont).help($0.predicate ?? "") }.width(min: 80, ideal: 160)
        }
        .structureStyle()
    }
}

private struct ForeignKeyList: View {
    @Environment(WorkspaceModel.self) private var workspace
    let keys: [ForeignKeyInfo]
    /// Of the table: the same one is not repeated in every row.
    let schema: String?

    var body: some View {
        Table(keys) {
            TableColumn("Columns") { Text($0.columns.joined(separator: ", ")).fontWeight(.medium) }.width(min: 80, ideal: 130)
            TableColumn("References") { key in
                Button("\(key.target.schema == schema ? key.target.name : key.target.qualifiedName) (\(key.targetColumns.joined(separator: ", ")))") { workspace.open(key.target, isPreview: false) }
                    .buttonStyle(.link)
                    .help("Open \(key.target.qualifiedName)")
            }
            .width(min: 100, ideal: 180)
            TableColumn("On update") { Text(action($0.onUpdate)).foregroundStyle(Palette.textSecondary) }.width(90)
            TableColumn("On delete") { Text(action($0.onDelete)).foregroundStyle(Palette.textSecondary) }.width(90)
            TableColumn("Name") { Text($0.name).foregroundStyle(Palette.textSecondary).help($0.name) }.width(min: 100, ideal: 220)
        }
        .structureStyle()
    }

    private func action(_ text: String?) -> String { text.map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() } ?? "–" }
}

private struct DefinitionView: View {
    let ddl: String
    let engine: Engine
    let clipboard: any Clipboard
    @State private var text: StatementText?

    var body: some View {
        VStack(alignment: .trailing, spacing: Spacing.small) {
            if let text { StatementView(text) }
            Button("Copy definition", systemImage: "document.on.document") { clipboard.copy(ddl) }.controlSize(.small)
            Spacer(minLength: 0)
        }
        .padding(Spacing.medium)
        .task { text = await Self.prepare(ddl, engine) }
    }

    @concurrent
    private static func prepare(_ ddl: String, _ engine: Engine) async -> StatementText { StatementText(ddl, language: QueryLanguage(engine: engine)) }
}

extension View {
    /// Small tables that are only read.
    func structureStyle() -> some View {
        tableStyle(.inset(alternatesRowBackgrounds: true)).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
    }
}
