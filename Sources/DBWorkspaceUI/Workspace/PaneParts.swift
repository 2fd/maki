import DBDesign
import SwiftUI

extension View {
    /// The bar at the top of a pane, or under its content, with controls and short texts.
    func paneBar(padding: CGFloat = Spacing.small) -> some View {
        self.padding(.horizontal, padding).frame(height: Metrics.barHeight + 4).background(Palette.surfaceBar)
    }

    /// The lists of the sidebar are dense, whatever the size that the user chose for the ones of the system.
    func sidebarList() -> some View { listStyle(.sidebar).environment(\.sidebarRowSize, .small) }
}

/// Under some rows that are not all: how many there are, and how to see more.
struct PartialRowsBar<Action: View>: View {
    let text: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: Spacing.small) {
            Text(text).foregroundStyle(Palette.text)
            action
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .font(.system(size: 11.5))
        .paneBar(padding: Spacing.medium)
    }
}
