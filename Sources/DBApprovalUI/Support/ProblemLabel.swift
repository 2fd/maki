import DBDesign
import SwiftUI

/// What went wrong, next to the control that caused it.
struct ProblemLabel: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xSmall) {
            Image(systemName: Tone.danger.symbol).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.danger)
        .accessibilityElement(children: .combine)
    }
}
