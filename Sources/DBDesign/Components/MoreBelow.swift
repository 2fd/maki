import SwiftUI

extension View {
    /// For a scroll view with something that nobody should miss. Its indicator is only visible for a moment, and a cut between two lines
    /// looks like the end.
    public func sayingWhenThereIsMore() -> some View { modifier(MoreBelow()) }
}

private struct MoreBelow: ViewModifier {
    @State private var hasMore = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY < $0.contentSize.height - 4 } action: { hasMore = $1 }
            // Over the content, because taking its place would change how much there is to scroll.
            .overlay(alignment: .bottom) {
                if hasMore {
                    HStack(spacing: Spacing.xSmall) {
                        Text("Scroll to read the rest")
                        Image(systemName: "arrow.down").accessibilityHidden(true)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, Spacing.medium)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Metrics.barHeight)
                    .background(Palette.surfaceBar)
                    .overlay(alignment: .top) { Rectangle().fill(Palette.separator).frame(height: 1) }
                    .allowsHitTesting(false)
                }
            }
    }
}
