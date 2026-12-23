import DBDesign
import SwiftUI

/// Two panes, one over the other, and a line between them that the user can drag. The host keeps the position, so it is still
/// there when the tab comes back.
struct SplitPanes<Top: View, Bottom: View>: View {
    /// Part of the height for the pane at the top.
    @Binding var share: Double
    /// What the line changes, for VoiceOver.
    let label: String
    @ViewBuilder let top: Top
    @ViewBuilder let bottom: Bottom

    private static var minimumTop: CGFloat { 64 }
    private static var minimumBottom: CGFloat { 120 }
    private static var standardShare: Double { 0.45 }

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            VStack(spacing: 0) {
                top.frame(height: topHeight(in: height))
                Hairline().overlay { handle(height) }.zIndex(1)
                bottom.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .coordinateSpace(.named(Self.space))
        }
    }

    private static var space: String { "split" }

    private func topHeight(in height: CGFloat) -> CGFloat { min(max(height * share, Self.minimumTop), max(height - Self.minimumBottom, Self.minimumTop)).rounded() }

    /// Wider than the line, so that it is easy to grab.
    private func handle(_ height: CGFloat) -> some View {
        Color.clear
            .frame(height: 9)
            .contentShape(.rect)
            .pointerStyle(.rowResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space)).onChanged { if height > 0 { set(topHeight(in: height, at: $0.location.y) / height) } })
            .onTapGesture(count: 2) { share = Self.standardShare }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(share.formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { set(share + ($0 == .increment ? 0.05 : -0.05)) }
    }

    private func topHeight(in height: CGFloat, at position: CGFloat) -> CGFloat { min(max(position, Self.minimumTop), max(height - Self.minimumBottom, Self.minimumTop)) }
    private func set(_ new: Double) { share = min(max(new, 0.05), 0.95) }
}
