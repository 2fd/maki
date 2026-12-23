import SwiftUI

/// A label and its value, for inspectors and details. Rows with the same `labelWidth` line up.
public struct KeyValueRow: View {
    private let label: String
    private let value: String?
    private let isMonospaced: Bool
    private let labelWidth: CGFloat

    /// A `nil` value is shown as a dash.
    public init(_ label: String, value: String?, isMonospaced: Bool = false, labelWidth: CGFloat = 96) {
        self.label = label
        self.value = value
        self.isMonospaced = isMonospaced
        self.labelWidth = labelWidth
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
            Text(label)
                .foregroundStyle(Palette.textSecondary)
                .frame(width: labelWidth, alignment: .leading)
            Text(value ?? "–")
                .font(isMonospaced ? Typography.dataFont : .system(size: 12))
                .foregroundStyle(value == nil ? Palette.textSecondary : Palette.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "None")
    }
}
