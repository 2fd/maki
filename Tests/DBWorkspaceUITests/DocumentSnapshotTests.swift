import DBCore
import DBDesign
import DBLanguage
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Draws the screens of MongoDB in every state.
extension WindowTests {
    @MainActor @Suite
    struct DocumentSnapshotTests {
        private let size = CGSize(width: 820, height: 520)

        private func fixture(_ tables: [FakeTable] = [.customers(40), .customers(9, name: "orders")], environment: ConnectionEnvironment = .staging, safeMode: SafeMode = .off) throws -> Fixture {
            try Fixture(FakeServer(tables, others: ["analytics": []]), engine: .mongodb, safeMode: safeMode, environment: environment, rowsPerPage: 20)
        }

        private func select(_ row: Int, in table: TableTabModel) { table.select(GridSelection(rows: [row], cell: GridCell(row: row, column: 1))) }

        /// One change of each kind in the first documents.
        private func stage(_ fixture: Fixture, _ table: TableTabModel) throws {
            select(0, in: table)
            fixture.workspace.perform(.edit)
            let editor = try #require(table.documentEditor)
            editor.text = editor.text.replacing("\"active\"", with: "\"paused\"")
            fixture.edit { editor.keep() }
            fixture.edit { table.deleteRows([2]) }
            select(1, in: table)
            fixture.edit { fixture.workspace.perform(.duplicateRows) }
        }

        @Test func collection() async throws {
            let fixture = try fixture()
            let table = try await fixture.open("customers")
            select(1, in: table)
            try await snapshot("documents-grid", size: size, in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.showDocuments)
            try await snapshot("documents-json", size: size, in: fixture.workspace) { WorkspaceDetail() }
            try stage(fixture, table)
            select(0, in: table)
            try await snapshot("documents-json-changed", size: CGSize(width: 820, height: 1100), in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.showData)
            try await snapshot("documents-grid-changed", size: size, in: fixture.workspace) { WorkspaceDetail() }
            let review = try await fixture.review(table)
            try await snapshot("documents-save", size: CGSize(width: 640, height: 440), in: fixture.workspace) { SaveReviewView(review: review, table: table) }
        }

        @Test func editor() async throws {
            let fixture = try fixture()
            let table = try await fixture.open("customers")
            select(1, in: table)
            fixture.workspace.perform(.edit)
            let editor = try #require(table.documentEditor)
            func draw(_ name: String) async throws {
                try await snapshot("document-editor-\(name)", size: CGSize(width: 680, height: 560), in: fixture.workspace) { DocumentEditorView(editor: editor, name: table.title) }
            }
            try await draw("valid")
            let text = editor.text
            editor.text = text.replacing("\"age\": 24", with: "\"age\": \"24\"").replacing("{ \"$numberLong\": \"1\" }", with: "1")
            try await draw("types")
            editor.text = text.replacing("\"age\": 24", with: "\"age\": twenty")
            try await draw("invalid")
            editor.cancel()
            fixture.workspace.perform(.addRow)
            let new = try #require(table.documentEditor)
            try await snapshot("document-editor-new", size: CGSize(width: 520, height: 360), in: fixture.workspace) { DocumentEditorView(editor: new, name: table.title) }
        }

        @Test func filterAndStructure() async throws {
            let fixture = try fixture()
            let table = try await fixture.open("customers")
            fixture.workspace.perform(.toggleFilters)
            try await snapshot("documents-filter-empty", size: CGSize(width: 820, height: 240), in: fixture.workspace) { WorkspaceDetail() }
            table.filter.text = #"{status: "paused", age: }"#
            table.applyFilter()
            try await until { !table.isLoading }
            try await snapshot("documents-filter-error", size: size, in: fixture.workspace) { WorkspaceDetail() }
            table.filter.text = #"{status: "none"}"#
            table.applyFilter()
            try await until { !table.isLoading }
            try await snapshot("documents-filter-no-match", size: CGSize(width: 640, height: 360), in: fixture.workspace) { WorkspaceDetail() }
            fixture.workspace.perform(.showStructure)
            for section in [StructureView.Section.columns, .indexes, .definition] {
                try await snapshot("documents-structure-\(section)", size: CGSize(width: 820, height: 340), in: fixture.workspace) { StructureView(table: table, section: section) }
            }
        }

        @Test func states() async throws {
            let fixture = try fixture([.collection([]), .collection([#"{"total":12}"#], name: "summary", kind: .view)], safeMode: .confirmWrites)
            let empty = try await fixture.open("things")
            try await snapshot("documents-empty", size: CGSize(width: 640, height: 320), in: fixture.workspace) { WorkspaceDetail() }
            empty.face = .documents
            try await fixture.open("summary")
            fixture.workspace.perform(.showDocuments)
            try await snapshot("documents-view", size: CGSize(width: 640, height: 240), in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func queryResult() async throws {
            let fixture = try fixture()
            let documents = FakeTable.customers(12)
            fixture.server.answer("db.customers.find({status: \"active\"})", ResultSet(columns: documents.structure.columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) }, rows: documents.rows, duration: .milliseconds(12), documents: documents.documents))
            let query = try await fixture.query("db.customers.find({status: \"active\"})")
            try await fixture.run(query)
            fixture.workspace.perform(.showDocuments)
            query.selectedResult?.selection = GridSelection(rows: [0], cell: GridCell(row: 0, column: 1))
            try await snapshot("documents-query", size: size, in: fixture.workspace) { WorkspaceDetail() }
        }

        @Test func window() async throws {
            let fixture = try fixture(environment: .production)
            let table = try await fixture.open("customers")
            fixture.workspace.perform(.showDocuments)
            select(1, in: table)
            for dark in [false, true] {
                let window = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1280, height: 720), dark: dark)
                try await Task.sleep(for: .milliseconds(600))
                try save(window.png(), as: "documents-window-\(dark ? "dark" : "light")")
            }
        }
    }
}
