import AppKit
import DBCore
import struct DBCore.SortOrder
import Testing
@testable import DBDesign

extension WindowTests {
    @MainActor @Suite
    struct GridTests {
        // MARK: Content

        @Test func showsNullEmptyTextAndNumbersDifferently() throws {
            var content = GridContent.sample(rows: 1, columns: 3)
            content.columns[2].kind = .integer
            content.rows = [[.null, .text(""), .int(7)]]
            #expect(content.cellText(at: GridCell(row: 0, column: 0)).style == .null)
            #expect(content.cellText(at: GridCell(row: 0, column: 1)) == GridCellText(.text("")))
            #expect(content.cellText(at: GridCell(row: 0, column: 1)).style == .value)
            #expect(content.isRightAligned(GridCell(row: 0, column: 2)))
            #expect(!content.isRightAligned(GridCell(row: 0, column: 1)))
            let grid = try GridHarness(content)
            #expect(grid.cellText(row: 0, column: 0) == "NULL")
            #expect(grid.cellText(row: 0, column: 1) == "Empty")
            #expect(grid.cellText(row: 0, column: 2) == "7")
        }

        @Test func insertedRowsShowWhatTheServerWillFillIn() {
            var content = GridContent.sample(rows: 1, columns: 2)
            content.rows = [[.null, .null]]
            content.rowStatus = [0: .inserted]
            content.editedCells = [GridCell(row: 0, column: 1)]
            #expect(content.cellText(at: GridCell(row: 0, column: 0)).text == "DEFAULT")
            #expect(content.cellText(at: GridCell(row: 0, column: 1)).text == "NULL")
        }

        @Test func hugeAndHostileValuesBecomeOneShortLine() {
            #expect(GridCellText(.text("a\r\nb\tc\u{0}")).text == "a↵b c\u{FFFD}")
            let long = GridCellText(.text(String(repeating: "x", count: 5_000_000)))
            #expect(long.text.count == GridCellText.maximumLength + 1)
            #expect(long.text.hasSuffix("…"))
            let marks = GridCellText(.text("a" + String(repeating: "\u{301}", count: 1_000_000)))
            #expect(marks.text.unicodeScalars.count <= GridCellText.maximumLength + 1)
            let bytes = GridCellText(.bytes(Data(repeating: 0x0A, count: 5_000_000)))
            #expect(bytes.text.hasPrefix("0x0a0a"))
            #expect(bytes.text.count < 500)
            #expect(GridCellText(.bytes(Data([1, 255]))).text == "0x01ff")
        }

        @Test func rowsWithMissingValuesDoNotCrash() async throws {
            var content = GridContent.sample(rows: 3, columns: 3)
            content.rows = [[], [.int(1)], [.int(1), .int(2), .int(3), .int(4)]]
            let grid = try GridHarness(content)
            #expect(grid.cellText(row: 0, column: 2) == "Empty")
            #expect(grid.cellText(row: 2, column: 2) == "3")
            grid.press(.downArrow)
            await grid.settle()
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 0))
        }

        /// DAT-8. What is edited and copied is the value.
        @Test func theFormatOnlyChangesHowValuesLook() async throws {
            var content = GridContent.sample(rows: 1, columns: 3)
            (content.columns[0].kind, content.columns[1].kind, content.columns[1].typeName) = (.integer, .temporal, "timestamp")
            content.rows = [[.int(1_234_567), .temporal("2026-01-31 14:30:05.123"), .text("2026-01-31")]]
            let grid = try GridHarness(content), width = grid.table.tableColumns[1].width
            #expect(grid.cellText(row: 0, column: 0) == "1234567" && grid.cellText(row: 0, column: 1) == "2026-01-31 14:30:05.123")
            grid.host.format = ValueFormat(date: .dayMonthYear, time: .hours24, number: .comma)
            await grid.settle()
            #expect((0..<3).map { grid.cellText(row: 0, column: $0) } == ["1,234,567", "31/01/2026 14:30", "2026-01-31"])
            #expect(grid.table.tableColumns[1].width < width, "The column follows the text")
            #expect(content.copiedText(for: GridSelection(rows: [0], cell: GridCell(row: 0, column: 0))) == "1234567")
            grid.press(.downArrow)
            grid.press(.rightArrow)
            grid.press(.carriageReturn)
            await grid.settle()
            #expect(grid.editorView?.string == "2026-01-31 14:30:05.123")
        }

        // MARK: Updates

        @Test func onlyChangedCellsAreDrawnAgain() async throws {
            let grid = try GridHarness(.sample())
            await grid.settle()
            _ = grid.offscreen.png()
            let views = (0..<4).compactMap { grid.table.view(atColumn: $0, row: 1, makeIfNecessary: false) }
            for view in views { view.needsDisplay = false }
            grid.host.content.rows[1][2] = .text("changed")
            // Without layout, which could draw.
            try await Task.sleep(for: .milliseconds(5))
            for _ in 0..<50 where grid.cellText(row: 1, column: 2) != "changed" { try await Task.sleep(for: .milliseconds(5)) }
            #expect(views.compactMap { ($0 as? GridCellView)?.accessibilityValue() as? String } == ["r1c0", "r1c1", "changed", "r1c3"])
            #expect(grid.table.view(atColumn: 2, row: 1, makeIfNecessary: false) === views[2])
        }

        @Test func rowsAreAddedWithoutLosingThePosition() async throws {
            let grid = try GridHarness(.sample(rows: 200))
            await grid.settle()
            grid.table.scrollRowToVisible(150)
            let position = grid.table.visibleRect.minY
            #expect(position > 0)
            grid.host.content.rows += GridContent.sample(rows: 100).rows
            await grid.settle()
            #expect(grid.table.numberOfRows == 300)
            #expect(grid.table.visibleRect.minY == position)
            grid.host.content = .sample(rows: 20)
            grid.host.content.loadID = 2
            await grid.settle()
            #expect(grid.table.numberOfRows == 20)
            #expect(grid.table.visibleRect.minY <= 0)
        }

        @Test func tellsTheHostOnceThatTheEndIsNear() async throws {
            let grid = try GridHarness(.sample(rows: 500)) { host in host.actions.reachEnd = { host.endCount += 1 } }
            await grid.settle()
            #expect(grid.host.endCount == 0)
            grid.table.scrollRowToVisible(495)
            grid.table.scrollRowToVisible(499)
            await grid.settle()
            #expect(grid.host.endCount == 1)
            grid.host.content.rows += GridContent.sample(rows: 500).rows
            await grid.settle()
            #expect(grid.host.endCount == 1)
            grid.table.scrollRowToVisible(999)
            await grid.settle()
            #expect(grid.host.endCount == 2)
        }

        // MARK: Selection and keys

        @Test func arrowsMoveTheFocusedCell() async throws {
            let grid = try GridHarness(.sample())
            grid.press(.downArrow)
            #expect(grid.host.selection == GridSelection(rows: [0], cell: GridCell(row: 0, column: 0)))
            grid.press(.downArrow)
            grid.press(.rightArrow)
            #expect(grid.host.selection == GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
            #expect((grid.table.accessibilityFocusedUIElement as? GridCellView)?.accessibilityValue() as? String == "r1c1")
            grid.press(.downArrow, .shift)
            grid.press(.downArrow, .shift)
            #expect(grid.host.selection == GridSelection(rows: [1, 2, 3], cell: GridCell(row: 3, column: 1)))
            grid.press(.upArrow, .shift)
            #expect(grid.host.selection.rows == [1, 2])
            grid.press(.downArrow, .command)
            #expect(grid.host.selection.cell == GridCell(row: 49, column: 1))
            #expect(grid.table.rows(in: grid.table.visibleRect).contains(49))
            grid.press(.end)
            #expect(grid.host.selection.cell == GridCell(row: 49, column: 3))
            grid.press(.rightArrow)
            grid.press(.downArrow)
            #expect(grid.host.selection.cell == GridCell(row: 49, column: 3))
            grid.press(.upArrow, .command)
            grid.press(.home)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 0))
        }

        @Test func tabWalksTheCellsInTheOrderOnScreen() async throws {
            let grid = try GridHarness(.sample(rows: 2, columns: 3))
            grid.table.moveColumn(2, toColumn: 0)
            grid.press(.downArrow)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 2))
            grid.press(.tab)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 0))
            grid.press(.tab)
            grid.press(.tab)
            #expect(grid.host.selection.cell == GridCell(row: 1, column: 2))
            grid.press(.backTab, .shift)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 1))
        }

        @Test func clicksSelectRowsAndFocusTheCell() async throws {
            let grid = try GridHarness(.sample())
            await grid.settle()
            grid.click(row: 2, column: 1)
            #expect(grid.host.selection == GridSelection(rows: [2], cell: GridCell(row: 2, column: 1)))
            grid.click(row: 4, column: 0, .command)
            #expect(grid.host.selection == GridSelection(rows: [2, 4], cell: GridCell(row: 4, column: 0)))
            grid.click(row: 4, column: 0, .command)
            #expect(grid.host.selection.rows == [2])
            #expect(grid.host.selection.cell?.row == 2)
        }

        @Test func theHostCanSelect() async throws {
            let grid = try GridHarness(.sample(rows: 300))
            await grid.settle()
            grid.host.selection = GridSelection(rows: [250], cell: GridCell(row: 250, column: 2))
            await grid.settle()
            #expect(grid.table.selectedRowIndexes == [250])
            #expect(grid.table.rows(in: grid.table.visibleRect).contains(250))
            // Out of range: a selection that belongs to other rows.
            grid.host.selection = GridSelection(rows: [900], cell: GridCell(row: 900, column: 99))
            await grid.settle()
            #expect(grid.table.selectedRowIndexes.isEmpty)
        }

        @Test func aSelectionFromTheStartIsScrolledIntoView() async throws {
            let grid = try GridHarness(.sample(rows: 300)) { $0.selection = GridSelection(rows: [280], cell: GridCell(row: 280, column: 0)) }
            await grid.settle()
            #expect(grid.table.rows(in: grid.table.visibleRect).contains(280))
            let first = try GridHarness(.sample(rows: 5, columns: 3)) { $0.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)) }
            await first.settle()
            #expect(first.table.visibleRect.minX == 0)
        }

        // MARK: Editing

        @Test func returnEditsAndSavesTheText() async throws {
            let grid = try GridHarness(.sample())
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            #expect(grid.editorView?.string == "r0c0")
            grid.type("new")
            grid.press(.carriageReturn)
            #expect(grid.editorView == nil)
            #expect(grid.window.firstResponder === grid.table)
            await grid.settle()
            #expect(grid.host.commits.map(\.cell) == [GridCell(row: 0, column: 0)])
            #expect(grid.host.commits.map(\.input) == [.text("new")])
            #expect(grid.cellText(row: 0, column: 0) == "new")
        }

        @Test func escapeAndUnchangedTextSaveNothing() async throws {
            let grid = try GridHarness(.sample())
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            grid.type("lost")
            grid.press(NSEvent.SpecialKey(rawValue: 0x1B))
            #expect(grid.editorView == nil)
            grid.press(.carriageReturn)
            grid.press(.carriageReturn)
            #expect(grid.editorView == nil)
            // The same text again is not a change.
            grid.press(.carriageReturn)
            grid.type("r0c0")
            grid.press(.carriageReturn)
            #expect(grid.host.commits.isEmpty)
        }

        @Test func tabSavesAndEditsTheNextEditableCell() async throws {
            var content = GridContent.sample(rows: 2, columns: 3)
            content.columns[1].isEditable = false
            let grid = try GridHarness(content)
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            grid.type("one")
            grid.press(.tab)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 2))
            // The host updates the row while the next cell is open.
            await grid.settle()
            #expect(grid.editorView?.string == "r0c2")
            grid.type("two")
            grid.press(.tab)
            #expect(grid.host.selection.cell == GridCell(row: 1, column: 0))
            grid.press(.backTab, .shift)
            #expect(grid.host.selection.cell == GridCell(row: 0, column: 2))
            #expect(grid.host.commits.map(\.input) == [.text("one"), .text("two")])
        }

        @Test func nullAndEmptyTextAreDifferent() async throws {
            var content = GridContent.sample(rows: 1, columns: 2)
            content.rows = [[.null, .text("x")]]
            let grid = try GridHarness(content)
            grid.press(.downArrow)
            // Opening a NULL and leaving keeps it.
            grid.press(.carriageReturn)
            grid.press(.carriageReturn)
            #expect(grid.host.commits.isEmpty)
            // Typing and deleting writes an empty text.
            grid.press(.carriageReturn)
            grid.type("a")
            grid.editorView?.deleteBackward(nil)
            grid.press(.carriageReturn)
            #expect(grid.host.commits.map(\.input) == [.text("")])
            // The shortcut writes NULL, with and without the editor.
            grid.press(.rightArrow)
            #expect(grid.shortcut("n", [.command, .control]))
            grid.press(.carriageReturn)
            grid.type("b")
            #expect(grid.shortcut("n", [.command, .control]))
            #expect(grid.editorView == nil)
            #expect(grid.host.commits.map(\.input) == [.text(""), .null, .null])
        }

        @Test func anInvalidValueKeepsTheEditorOpen() async throws {
            let grid = try GridHarness(.sample())
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            grid.type("invalid")
            grid.press(.carriageReturn)
            #expect(grid.editorView?.string == "invalid")
            // Neither the focus nor a click can leave it.
            #expect(!grid.window.makeFirstResponder(nil))
            grid.click(row: 3, column: 1)
            #expect(grid.editorView != nil)
            #expect(grid.host.selection.rows == [0])
            grid.press(NSEvent.SpecialKey(rawValue: 0x1B))
            #expect(grid.editorView == nil)
            #expect(grid.host.commits.isEmpty)
        }

        @Test func losingTheFocusSaves() async throws {
            let grid = try GridHarness(.sample())
            await grid.settle()
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            grid.type("kept")
            #expect(grid.window.makeFirstResponder(nil))
            #expect(grid.host.commits.map(\.input) == [.text("kept")])
            #expect(grid.editorView == nil)
            grid.click(row: 1, column: 1, count: 2)
            #expect(grid.editorView?.string == "r1c1")
        }

        @Test func anEditNeverMovesToAnotherRow() async throws {
            let grid = try GridHarness(.sample())
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            grid.type("mine")
            grid.host.content.rows.insert([.text("new"), .null, .null, .null], at: 0)
            await grid.settle()
            #expect(grid.editorView == nil)
            #expect(grid.host.commits.isEmpty)

            grid.press(.carriageReturn)
            grid.type("mine")
            grid.host.content.loadID = 9
            await grid.settle()
            #expect(grid.editorView == nil)
            #expect(grid.host.commits.isEmpty)
        }

        @Test func deletedRowsAndReadOnlyColumnsCannotBeEdited() async throws {
            var content = GridContent.sample(rows: 2, columns: 2)
            content.rowStatus = [0: .deleted]
            content.columns[1].isEditable = false
            let grid = try GridHarness(content)
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            #expect(grid.editorView == nil)
            #expect(!grid.shortcut("n", [.command, .control]))
            grid.press(.downArrow)
            grid.press(.rightArrow)
            grid.press(.carriageReturn)
            #expect(grid.editorView == nil)
            #expect(grid.host.commits.isEmpty)
        }

        @Test func lineBreaksSurviveAnEdit() async throws {
            var content = GridContent.sample(rows: 1, columns: 1)
            content.rows = [[.text("one\ntwo")]]
            let grid = try GridHarness(content)
            grid.press(.downArrow)
            grid.press(.carriageReturn)
            #expect(grid.editorView?.string == "one\ntwo")
            grid.editorView?.setSelectedRange(NSRange(location: 7, length: 0))
            grid.type("\nthree")
            grid.press(.carriageReturn)
            #expect(grid.host.commits.map(\.input) == [.text("one\ntwo\nthree")])
        }

        @Test func hugeValuesAreNotEditedInTheGrid() async throws {
            var content = GridContent.sample(rows: 1, columns: 2)
            content.rows = [[.text(String(repeating: "x", count: 5_000_000)), .bytes(Data(count: 5_000_000))]]
            let grid = try GridHarness(content)
            grid.press(.downArrow)
            for _ in 0..<2 {
                #expect(ContinuousClock().measure { grid.press(.carriageReturn) } < .seconds(1))
                #expect(grid.editorView?.isEditable == false)
                grid.press(NSEvent.SpecialKey(rawValue: 0x1B))
                #expect(grid.editorView == nil)
                grid.press(.carriageReturn)
                grid.press(.carriageReturn)
                #expect(grid.editorView == nil)
                grid.press(.rightArrow)
            }
            #expect(grid.host.commits.isEmpty)
        }

        // MARK: Commands

        @Test func deleteAsksForTheSelectedRows() async throws {
            let grid = try GridHarness(.sample()) { host in host.actions.deleteRows = { host.deleted.append($0) } }
            grid.press(.downArrow)
            grid.press(.downArrow, .shift)
            grid.press(.delete)
            #expect(grid.host.deleted == [[0, 1]])
        }

        @Test func copiesTheCellOrTheRows() {
            var content = GridContent.sample(rows: 3, columns: 2)
            content.rows[1][0] = .null
            #expect(content.copiedText(for: GridSelection(rows: [0], cell: GridCell(row: 0, column: 1))) == "r0c1")
            #expect(content.copiedText(for: GridSelection(rows: [1], cell: GridCell(row: 1, column: 0))) == "NULL")
            let rows = content.copiedText(for: GridSelection(rows: [0, 2], cell: GridCell(row: 0, column: 1)))
            #expect(rows?.contains("r0c0\tr0c1") == true && rows?.contains("r2c0\tr2c1") == true && rows?.contains("NULL") == false)
            #expect(content.copiedText(for: GridSelection()) == nil)
            #expect(content.copiedText(for: GridSelection(rows: [77])) == nil)
        }

        @Test func theHostCanReplaceCopy() async throws {
            var copied: [GridSelection] = []
            let grid = try GridHarness(.sample()) { $0.actions.copy = { copied.append($0) } }
            grid.press(.downArrow)
            grid.table.perform(#selector(NSText.copy(_:)), with: nil)
            #expect(copied == [GridSelection(rows: [0], cell: GridCell(row: 0, column: 0))])
        }

        @Test func theContextMenuActsOnTheClickedCell() async throws {
            var chosen: [GridSelection] = []
            var content = GridContent.sample()
            content.columns[1].isNullable = false
            let grid = try GridHarness(content) { host in
                host.actions.menu = { selection in
                    [GridMenuItem("Duplicate row") { chosen.append(selection) }, .separator, GridMenuItem("Copy as", children: [GridMenuItem("CSV") {}])]
                }
            }
            await grid.settle()
            let menu = try #require(grid.contextMenu(row: 3, column: 2))
            #expect(grid.host.selection == GridSelection(rows: [3], cell: GridCell(row: 3, column: 2)))
            #expect(menu.items.map(\.title) == ["Copy", "Edit value", "Set to NULL", "Set to empty text", "", "Duplicate row", "", "Copy as"])
            #expect(menu.items.last?.submenu?.items.map(\.title) == ["CSV"])
            menu.performActionForItem(at: 2)
            menu.performActionForItem(at: 5)
            #expect(grid.host.commits.map(\.input) == [.null])
            #expect(chosen == [GridSelection(rows: [3], cell: GridCell(row: 3, column: 2))])
            let other = try #require(grid.contextMenu(row: 3, column: 1))
            #expect(!other.items.map(\.title).contains("Set to NULL"))
        }

        // MARK: Columns

        @Test func headersCycleThroughTheOrders() {
            let name = [SortOrder(column: "name")]
            #expect([].toggling("name", isAdditive: false) == name)
            #expect(name.toggling("name", isAdditive: false) == [SortOrder(column: "name", ascending: false)])
            #expect([SortOrder(column: "name", ascending: false)].toggling("name", isAdditive: false).isEmpty)
            #expect(name.toggling("age", isAdditive: false) == [SortOrder(column: "age")])
            #expect(name.toggling("age", isAdditive: true) == [SortOrder(column: "name"), SortOrder(column: "age")])
            #expect((name + [SortOrder(column: "age", ascending: false)]).toggling("age", isAdditive: true) == name)
            #expect((name + [SortOrder(column: "age")]).toggling("name", isAdditive: true) == [SortOrder(column: "name", ascending: false), SortOrder(column: "age")])
        }

        @Test func clickingAHeaderAsksForTheOrder() async throws {
            let grid = try GridHarness(.sample()) { host in host.actions.sort = { host.sort = $0 } }
            let column = grid.table.tableColumns[1]
            grid.table.delegate?.tableView?(grid.table, didClick: column)
            #expect(grid.host.sort == [SortOrder(column: "c1")])
            await grid.settle()
            grid.table.delegate?.tableView?(grid.table, didClick: column)
            #expect(grid.host.sort == [SortOrder(column: "c1", ascending: false)])
        }

        @Test func remembersOrderAndWidths() async throws {
            let grid = try GridHarness(.sample()) { $0.layout = GridLayout(order: [2, 0, 1, 3], widths: [0: 222]) }
            await grid.settle()
            #expect(grid.table.tableColumns.map(\.title) == ["c2", "c0", "c1", "c3"])
            #expect(grid.table.tableColumns[1].width == 222)
            grid.table.moveColumn(0, toColumn: 3)
            grid.table.tableColumns[0].width = 150
            #expect(grid.host.layout.order == [0, 1, 3, 2])
            #expect(grid.host.layout.widths[0] == 150)
            // Other columns start from scratch, and a layout that does not fit them is harmless.
            grid.host.content = .sample(rows: 3, columns: 2)
            await grid.settle()
            #expect(grid.table.numberOfColumns == 2)
        }

        @Test func columnsStartAsWideAsTheirContent() async throws {
            var content = GridContent.sample(rows: 3, columns: 3)
            content.rows[1][1] = .text(String(repeating: "wide ", count: 7))
            content.rows[1][2] = .text(String(repeating: "wide ", count: 700))
            let grid = try GridHarness(content)
            let widths = grid.table.tableColumns.map(\.width)
            #expect(widths[0] < widths[1])
            #expect(widths[1] < widths[2])
            #expect(widths[2] <= 360)

            var empty = content
            empty.rows = []
            let late = try GridHarness(empty)
            late.host.content = content
            await late.settle()
            #expect(late.table.tableColumns.map(\.width) == widths)
        }

        // MARK: Speed

        @Test func aLargeTableStaysFast() async throws {
            let row: ResultRow = (0..<50).map { $0 % 7 == 3 ? .null : .text("value \($0)") }
            var content = GridContent.sample(rows: 0, columns: 50)
            content.rows = Array(repeating: row, count: 100_000)
            let clock = ContinuousClock()
            var grid: GridHarness?
            let opening = try clock.measure { grid = try GridHarness(content, size: CGSize(width: 1400, height: 900)) }
            let harness = try #require(grid)
            await harness.settle()
            _ = harness.offscreen.png()

            var steps: [Duration] = []
            for step in 1...60 {
                steps.append(clock.measure {
                    harness.table.scroll(NSPoint(x: 0, y: CGFloat(step) * 1100))
                    harness.window.layoutIfNeeded()
                })
            }
            let update = clock.measure {
                harness.host.content.rows[50_000][1] = .text("changed")
                harness.window.layoutIfNeeded()
            }
            let drawing = clock.measure { _ = harness.offscreen.png() }
            let built = harness.table.descendants(GridCellView.self).count
            print("opening \(opening), scroll page median \(steps.sorted()[30]) max \(steps.max() ?? .zero), update \(update), full drawing \(drawing), cell views \(built)")
            // Generous limits: debug builds on a busy machine. Growth with the size of the table would exceed them by far.
            #expect(opening < .seconds(3))
            #expect(steps.sorted()[30] < .milliseconds(120))
            #expect(built < 10_000)
        }
}
}
