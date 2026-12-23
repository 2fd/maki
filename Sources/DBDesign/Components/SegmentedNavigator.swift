import SwiftUI

/// Switches between the few lists of a sidebar, or the few faces of one value.
public struct SegmentedNavigator<Item: Hashable>: View {
    @Binding private var selection: Item
    private let label: String
    private let items: [(item: Item, title: String)]

    /// - Parameter label: what is being chosen, for VoiceOver.
    public init(_ label: String, selection: Binding<Item>, items: [(item: Item, title: String)]) {
        _selection = selection
        self.label = label
        self.items = items
    }

    public var body: some View {
        Picker(label, selection: $selection) {
            ForEach(items, id: \.item) { Text($0.title).tag($0.item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .buttonSizing(.flexible)
    }
}
