import DBCore
import DBDesign
import SwiftUI

/// For how long the approval counts (APR-9), as wide as its longest option. It looks like the chosen part of `LevelPicker`, next to it. The menu of macOS lets see what is behind it,
/// which here is a line between two colors, and gets lost there.
struct DurationMenu: View {
    let durations: [ApprovalDuration]
    @Binding var duration: ApprovalDuration
    /// What the chosen one means.
    let explanation: String

    var body: some View {
        Menu {
            Picker("Approve", selection: $duration) {
                ForEach(ApprovalDuration.groups, id: \.self) { group in
                    Section { ForEach(group.filter(durations.contains), id: \.self) { Text($0.displayName).tag($0) } }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: Spacing.small) {
                ZStack(alignment: .leading) {
                    // The longest one gives the width, so that it does not change with the choice.
                    ForEach(durations, id: \.self) { Text($0.displayName).hidden() }
                    Text(duration.displayName).foregroundStyle(Palette.text)
                }
                Image(systemName: "chevron.up.chevron.down").imageScale(.small).fontWeight(.semibold).foregroundStyle(Palette.textSecondary)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(height: LevelPicker.size.height)
            .background { RaisedFill(cornerRadius: LevelPicker.cornerRadius) }
            .overlay { ControlOutline() }
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(explanation)
        .accessibilityLabel("Approve")
        .accessibilityValue(duration.displayName)
        .accessibilityHint(explanation)
    }
}

/// What stands out of the panel: white in light, and lighter than anything around it in dark, as far as red and blue text can still be read on it.
struct RaisedFill: View {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(scheme == .dark ? AnyShapeStyle(Palette.outline.opacity(0.33)) : AnyShapeStyle(Palette.surface))
            .background(Palette.surfaceBar, in: .rect(cornerRadius: cornerRadius))
            .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
    }
}

struct ControlOutline: View {
    var body: some View { RoundedRectangle(cornerRadius: LevelPicker.cornerRadius).strokeBorder(Palette.outline.opacity(0.7), lineWidth: 1).allowsHitTesting(false) }
}
