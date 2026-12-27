import DBCore
import struct DBCore.SortOrder
import SwiftUI

/// A table of data (DAT-1): it only builds the cells on screen, so 100,000 rows scroll like 100.
///
/// Keys: arrows move the focused cell, with Shift they extend the selection and with ⌘ they go to the edge; Tab goes to the next
/// cell; Return edits; ⌃⌘N writes NULL; Delete asks to delete the rows. While editing, Return and Tab save, Esc cancels and
/// ⌥Return adds a line. Taking the focus away from the grid also saves.
public struct DataGrid: View {
    private let input: GridInputs
    @Environment(\.valueFormat) private var format

    /// - Parameters:
    ///   - label: what the rows are, for VoiceOver.
    ///   - sort: columns that sort the rows; the grid shows them, and the host does the sorting.
    ///   - layout: keeps the order and the widths of the columns when the view goes away.
    public init(_ label: String, content: GridContent, selection: Binding<GridSelection>, sort: [SortOrder] = [], layout: Binding<GridLayout>? = nil,
                actions: GridActions = GridActions()) {
        input = GridInputs(label: label, content: content, selection: selection, sort: sort, layout: layout, actions: actions)
    }

    public var body: some View { GridRepresentable(input: input.showing(format)) }
}

struct GridInputs {
    var label: String
    var content: GridContent
    @Binding var selection: GridSelection
    var sort: [SortOrder]
    var layout: Binding<GridLayout>?
    var actions: GridActions
    var format = ValueFormat()

    init(label: String, content: GridContent, selection: Binding<GridSelection>, sort: [SortOrder], layout: Binding<GridLayout>?, actions: GridActions) {
        self.label = label
        self.content = content
        _selection = selection
        self.sort = sort
        self.layout = layout
        self.actions = actions
    }

    func showing(_ format: ValueFormat) -> GridInputs {
        var copy = self
        copy.format = format
        return copy
    }
}

extension EnvironmentValues {
    /// How every `DataGrid` inside shows dates, times and numbers (DAT-8).
    @Entry public var valueFormat = ValueFormat()
}

private struct GridRepresentable: NSViewRepresentable {
    let input: GridInputs

    func makeCoordinator() -> GridController { GridController(input: input) }
    func makeNSView(context: Context) -> GridContainerView { context.coordinator.container }
    func updateNSView(_ view: GridContainerView, context: Context) { context.coordinator.update(input) }
    static func dismantleNSView(_ view: GridContainerView, coordinator: GridController) { coordinator.stop() }
}
