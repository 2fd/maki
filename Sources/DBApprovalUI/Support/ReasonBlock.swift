import DBDesign
import SwiftUI

/// Text of the requester, set apart from the words of the app (APR-2).
struct ReasonBlock: View {
    private let title: String
    private let text: String

    init(reason: String) { (title, text) = ("Reason given by the requester", reason) }
    init(comments: String) { (title, text) = ("Comments of the requester in the query", comments) }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            Text(title).font(Typography.labelFont).foregroundStyle(Palette.textSecondary)
            Text(text)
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
