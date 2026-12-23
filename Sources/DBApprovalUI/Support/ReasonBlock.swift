import DBDesign
import SwiftUI

/// Text of the requester, set apart from the words of the app (APR-2).
struct ReasonBlock: View {
    let reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Text("Reason given by the requester").font(Typography.labelFont).foregroundStyle(Palette.textSecondary)
            Text(reason)
                .font(.system(size: 13))
                .foregroundStyle(Palette.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Spacing.medium)
                .overlay(alignment: .leading) { Capsule().fill(Palette.outline).frame(width: 2) }
        }
        .accessibilityElement(children: .combine)
    }
}
