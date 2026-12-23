import AppKit
import DBCore
import struct DBCore.SortOrder
import SwiftUI
import Testing
@testable import DBDesign

/// Draws every component to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct SnapshotTests {
        @Test func smallComponents() async throws {
            try await snapshot("components", size: CGSize(width: 720, height: 440)) {
                VStack(alignment: .leading, spacing: Spacing.large) {
                    HStack { ForEach(ServiceKind.allCases) { EngineIcon($0, size: 28) }; ForEach(ServiceKind.allCases) { EngineIcon($0) } }
                    HStack { ForEach(ConnectionEnvironment.allCases, id: \.self) { EnvironmentBadge($0) } }
                    HStack {
                        StatusPill("Connected", tone: .success)
                        StatusPill("Writes data", tone: .warning)
                        StatusPill("Drops a table", tone: .danger)
                        StatusPill("Idle")
                        StatusPill("Read-only", tone: .info, symbol: "lock")
                    }
                    HStack { Badge(3); Badge(12_345, tone: .info); Badge("PK", tone: .warning); Badge(120, tone: .danger) }
                    HStack { ForEach(ConnectionColor.allCases, id: \.self) { Circle().fill($0.themeColor).frame(width: 12, height: 12) } }
                    HStack {
                        SearchField(text: .constant(""), prompt: "Filter tables").frame(width: 220)
                        SearchField(text: .constant("orders"), prompt: "Filter tables").frame(width: 220)
                    }
                    SegmentedNavigator("Sidebar", selection: .constant(0), items: [(0, "Tables"), (1, "Queries"), (2, "History")]).frame(width: 260)
                    VStack(spacing: 0) {
                        KeyValueRow("Host", value: "db.example.com:5432", isMonospaced: true)
                        KeyValueRow("Comment", value: nil)
                        KeyValueRow("Description", value: "A longer text that needs more than one line when the panel is narrow, as the inspector usually is.")
                    }
                    .frame(width: 300)
                }
                .padding(Spacing.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }

        @Test func states() async throws {
            try await snapshot("states", size: CGSize(width: 900, height: 300)) {
                HStack(spacing: 0) {
                    EmptyState("No rows", message: "The table is empty or the filter hides every row.", symbol: "tablecells", actionTitle: "Clear filter") {}
                    Divider()
                    ErrorState("Could not load the table", message: "relation \"orders\" does not exist (42P01)", detail: "LINE 1: SELECT * FROM orders\n                      ^") {}
                    Divider()
                    LoadingState("Loading rows…") {}
                }
            }
        }

        @Test func statement() async throws {
            let normal = """
                -- Orders of this month
                SELECT u.id, u.name, count(*) AS orders, 'año 你好 👨‍👩‍👧 שלום' , 'עולם'
                FROM users u
                JOIN orders o ON o.user_id = u.id
                WHERE o.created_at > now() - interval '30 days' AND u.status IN ('active', 'trial') AND u.country = 'AR'
                GROUP BY 1, 2;
                """
            let hostile = "DELETE FROM users /* \u{202E} keep */ WHERE id = 1\u{200B}0 -- ok\rOR 1=1"
            let long = (1...80).map { "SELECT \($0) FROM t;" }.joined(separator: "\n")
            let oneLine = "INSERT INTO v VALUES " + (1...160).map { "(\($0), 'name \($0)')" }.joined(separator: ", ") + "; DROP TABLE v"
            try await snapshot("statement", size: CGSize(width: 620, height: 660)) {
                VStack(spacing: Spacing.large) {
                    StatementView(StatementText(normal, language: .sql(.postgres)))
                    StatementView(StatementText(hostile, language: .sql(.postgres)))
                    StatementView(StatementText(long, language: .sql(.mysql))).frame(maxHeight: 180)
                    StatementView(StatementText(oneLine, language: .sql(.postgres))).frame(maxHeight: 120)
                }
                .padding(Spacing.large)
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }

        @Test func editor() async throws {
            let sql = """
                -- Active users and their orders
                SELECT u.id, u.name, count(*) AS total
                FROM users u
                JOIN orders o ON (o.user_id = u.id AND o.total > 100.50)
                WHERE u.status IN ('active', 'trial')
                  AND u.created_at > $1
                  AND u.nme LIKE 'A%' /* typo */
                GROUP BY u.id, u.name
                ORDER BY total DESC;


                SELECT 1
                """
            let mongo = "db.users.find({ age: { $gt: 21 }, name: /^a/i }).limit(10)"
            let bracket = (sql as NSString).range(of: "ON (").upperBound
            let error = (sql as NSString).range(of: "nme").location
            try await snapshot("editor", size: CGSize(width: 640, height: 320)) {
                VStack(spacing: 0) {
                    QueryEditor(text: .constant(sql), selection: .constant(bracket..<bracket), language: .sql(.postgres),
                                marker: EditorMarker(offset: error, message: "column u.nme does not exist"))
                    Divider()
                    QueryEditor(text: .constant(mongo), selection: .constant(0..<0), language: .mongo, style: EditorStyle(fontName: "Menlo", fontSize: 11))
                        .frame(height: 60)
                }
            }
        }

        @Test func completionList() async throws {
            let model = CompletionListModel()
            model.show([
                EditorCompletion("orders", detail: "table", kind: .table), EditorCompletion("order_items", detail: "table", kind: .table),
                EditorCompletion("ORDER BY", kind: .keyword), EditorCompletion("last_order_id", detail: "bigint", kind: .column),
                EditorCompletion("row_number", detail: "function", kind: .function),
            ], query: "ord")
            try await snapshot("completion", size: CGSize(width: 372, height: 150)) {
                CompletionList(model: model).frame(width: CompletionList.size(for: 5).width, height: CompletionList.size(for: 5).height)
            }
        }

        @Test func values() async throws {
            let json = #"{"_id": {"$oid": "65f0c1"}, "name": "Ana \u00f1", "tags": ["a", "b"], "total": 1250.50, "active": true, "address": {"city": "Buenos Aires", "zip": null}, "empty": []}"#
            let bytes = Data((0..<600).map { UInt8(truncatingIfNeeded: $0 &* 7) })
            try await snapshot("values", size: CGSize(width: 1160, height: 420)) {
                HStack(spacing: 1) {
                    ValueViewer(.json(json)).frame(width: 280)
                    CodeTextPane(text: LaidOutText(JSONOutline(json)?.prettyPrinted() ?? ""), language: .mongo).frame(width: 260)
                    ValueViewer(.bytes(bytes))
                    VStack(spacing: 1) {
                        ValueViewer(.text("A long text that wraps in the inspector.\nWith a second line: año 你好."))
                        ValueViewer(.null)
                    }
                    .frame(width: 240)
                }
            }
            try await snapshot("values-narrow", size: CGSize(width: 260, height: 300)) { ValueViewer(.bytes(bytes)) }
        }

        private var people: GridContent {
            let columns = [
                GridColumn(name: "id", typeName: "int8", kind: .integer, isPrimaryKey: true, isNullable: false, isEditable: true),
                GridColumn(name: "name", typeName: "text", kind: .text, isEditable: true),
                GridColumn(name: "email", typeName: "varchar(255)", kind: .text, isEditable: true),
                GridColumn(name: "balance", typeName: "numeric", kind: .decimal, isEditable: true),
                GridColumn(name: "active", typeName: "bool", kind: .boolean, isEditable: true),
                GridColumn(name: "settings", typeName: "jsonb", kind: .json, isEditable: true),
                GridColumn(name: "created_at", typeName: "timestamptz", kind: .temporal, isEditable: true),
            ]
            let names = ["Ana Pérez", "李小龙", "Line one\nline two", ""]
            let settings = DBValue.json(#"{"theme": "dark", "tags": ["a", "b"], "limits": {"rows": 1000}}"#)
            var rows: [ResultRow] = []
            for index in 1...12 {
                let email: DBValue = index % 3 == 0 ? .null : .text("user\(index)@example.com")
                rows.append([.int(Int64(index)), .text(names[index % 4]), email, .decimal("\(index * 1234).50"), .bool(index % 2 == 0), settings,
                             .temporal("2026-12-21 18:0\(index % 10):00+00")])
            }
            rows.append([.null, .text("New person"), .null, .null, .bool(true), .null, .null])
            let edited = [GridCell(row: 1, column: 1), GridCell(row: 5, column: 2), GridCell(row: 12, column: 1), GridCell(row: 12, column: 4)]
            return GridContent(loadID: 1, columns: columns, rows: rows, rowStatus: [1: .edited, 3: .deleted, 5: .edited, 12: .inserted],
                               editedCells: Set(edited), firstRowNumber: 301)
        }

        @Test func grid() async throws {
            let content = people
            let sort = [SortOrder(column: "name"), SortOrder(column: "balance", ascending: false)]
            let selection = GridSelection(rows: [5, 6], cell: GridCell(row: 5, column: 1))
            try await snapshot("grid", size: CGSize(width: 1000, height: 420)) {
                DataGrid("Users", content: content, selection: .constant(selection), sort: sort, actions: GridActions(commit: { _, _ in }))
            }
        }

        @Test func gridWhileEditing() async throws {
            let escape = NSEvent.SpecialKey(rawValue: 0x1B)
            for dark in [false, true] {
                let theme = dark ? "dark" : "light"
                let grid = try GridHarness(people, size: CGSize(width: 1000, height: 420), dark: dark) {
                    $0.selection = GridSelection(rows: [5, 6], cell: GridCell(row: 5, column: 1))
                }
                await grid.settle()
                // A window that is not shown never has the focus.
                grid.table.enumerateAvailableRowViews { row, _ in row.isEmphasized = true }
                try save(grid.offscreen.png(), as: "grid-focused-\(theme)", width: 1000)
                grid.press(.leftArrow)
                grid.press(.upArrow)
                grid.press(.carriageReturn)
                grid.type("invalid")
                grid.press(.carriageReturn)
                try save(grid.offscreen.png(), as: "grid-error-\(theme)", width: 1000)
                grid.press(escape)
                grid.press(.rightArrow)
                grid.press(.rightArrow)
                grid.press(.downArrow)
                grid.press(.carriageReturn)
                try save(grid.offscreen.png(), as: "grid-null-\(theme)", width: 1000)
                grid.press(escape)
                for _ in 0..<3 { grid.press(.rightArrow) }
                grid.press(.carriageReturn)
                try save(grid.offscreen.png(), as: "grid-long-\(theme)", width: 1000)
            }
        }
}
}
