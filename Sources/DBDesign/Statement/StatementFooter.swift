import SwiftUI

/// How much of a statement is on screen. An object, so that scrolling only redraws the footer and does not measure the text again.
@MainActor @Observable
final class StatementViewport {
    enum Rest: Equatable {
        case nothing
        case rows(Int)
        /// There is more, but the text is too long to measure.
        case unknown
    }

    private(set) var overflows = false
    private(set) var rest = Rest.nothing

    func update(overflows: Bool, rest: Rest) {
        if self.overflows != overflows { self.overflows = overflows }
        if self.rest != rest { self.rest = rest }
    }
}

/// How long the statement is, and how much is left below.
struct StatementFooter: View {
    let size: String
    let viewport: StatementViewport

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content(Self.instruction(for: viewport.rest))
            content(Self.shortInstruction(for: viewport.rest))
        }
        .lineLimit(1)
        .font(.system(size: 11))
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Metrics.barHeight)
        .background(Palette.surfaceBar)
        .overlay(alignment: .top) { Rectangle().fill(Palette.separator).frame(height: 1) }
        .accessibilityElement(children: .combine)
    }

    private func content(_ instruction: String?) -> some View {
        HStack(spacing: Spacing.xSmall) {
            Text(size).fontWeight(.semibold)
            if let instruction {
                Text("· \(instruction)").monospacedDigit()
                Image(systemName: "arrow.down").accessibilityHidden(true)
            }
        }
    }

    static func instruction(for rest: StatementViewport.Rest) -> String? {
        switch rest {
        case .nothing: nil
        case .rows(1): "Scroll to read 1 more row"
        case .rows(let count): "Scroll to read \(count.formatted()) more rows"
        case .unknown: "Scroll to read the rest"
        }
    }

    /// For narrow panels, such as the detail of the agent activity.
    static func shortInstruction(for rest: StatementViewport.Rest) -> String? {
        switch rest {
        case .nothing: nil
        case .rows(1): "1 more row"
        case .rows(let count): "\(count.formatted()) more rows"
        case .unknown: "More below"
        }
    }
}
