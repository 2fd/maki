import SwiftUI

/// Two views, one over the other. If there is no room for all of both, each one gets what it needs up to half of it, and then what the
/// other one leaves. Both have to accept less height than their ideal one.
struct SharedHeight: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = sizes(proposal, subviews)
        return CGSize(width: proposal.width ?? sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(0, +) + gaps(subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.minY
        for (view, size) in zip(subviews, sizes(ProposedViewSize(width: bounds.width, height: bounds.height), subviews)) {
            view.place(at: CGPoint(x: bounds.minX, y: top), proposal: ProposedViewSize(width: bounds.width, height: size.height))
            top += size.height + spacing
        }
    }

    private func gaps(_ subviews: Subviews) -> CGFloat { spacing * CGFloat(max(subviews.count - 1, 0)) }

    private func sizes(_ proposal: ProposedViewSize, _ subviews: Subviews) -> [CGSize] {
        let ideal = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        guard let height = proposal.height, height.isFinite else { return ideal }
        var available = max(0, height - gaps(subviews))
        return subviews.indices.map { index in
            let others = ideal[(index + 1)...].map(\.height).reduce(0, +)
            let share = max(available - others, index + 1 < subviews.count ? available / 2 : available)
            guard ideal[index].height > share else {
                available -= ideal[index].height
                return ideal[index]
            }
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: proposal.width, height: share))
            available = max(0, available - size.height)
            return size
        }
    }
}
