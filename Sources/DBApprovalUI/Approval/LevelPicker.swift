import DBCore
import DBDesign
import SwiftUI

/// What the approval is for (APR-10): from reading to deleting, each one with the ones before it. What the connection denies cannot be chosen, and what
/// it allows needs nobody.
struct LevelPicker: View {
    private static let segment = CGSize(width: 82, height: 20), inset: CGFloat = 2
    static let size = CGSize(width: segment.width * CGFloat(AgentAction.allCases.count) + inset * 2, height: segment.height + inset * 2), cornerRadius = Metrics.cornerRadius

    let level: AgentAction
    /// The ones that can be chosen: what the request needs, and more.
    let levels: [AgentAction]
    let access: AgentAccess
    let choose: (AgentAction) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) { ForEach(AgentAction.allCases, id: \.self, content: segment) }
            .background(alignment: .leading) { chosen }
            .padding(Self.inset)
            .background { track }
            .overlay { ControlOutline() }
            .animation(.snappy(duration: 0.15), value: level)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Level to approve")
    }

    /// One piece from the first action to the level, because approving one approves the ones before it.
    private var chosen: some View {
        RaisedFill(cornerRadius: Self.cornerRadius - Self.inset)
            .frame(width: Self.segment.width * CGFloat((AgentAction.allCases.firstIndex(of: level) ?? 0) + 1), height: Self.segment.height)
    }

    /// Darker than what is around it. It covers the line between them.
    private var track: some View {
        RoundedRectangle(cornerRadius: Self.cornerRadius)
            .fill(scheme == .dark ? AnyShapeStyle(Palette.surface) : AnyShapeStyle(Palette.outline.opacity(0.2)))
            .background(Palette.surfaceBar, in: .rect(cornerRadius: Self.cornerRadius))
    }

    private func segment(_ action: AgentAction) -> some View {
        let permission = access[action], isCovered = action <= level
        // Red warns that what is approved can delete.
        let color: ThemeColor = permission == .deny ? Palette.textSecondary : level == .delete ? Palette.danger : Palette.info
        return Button { choose(action) } label: {
            Text(action.displayName)
                .strikethrough(permission == .deny)
                .font(.system(size: 12, weight: isCovered ? .semibold : .regular))
                .foregroundStyle(color)
                .opacity(permission == .deny ? 0.6 : 1)
                .frame(width: Self.segment.width, height: Self.segment.height)
                .contentShape(.rect)
        }
        .buttonStyle(SegmentStyle())
        .disabled(!levels.contains(action))
        .help(help(action, permission))
        .accessibilityLabel(action.displayName)
        .accessibilityHint(help(action, permission))
        .accessibilityAddTraits(isCovered ? .isSelected : [])
    }

    private func help(_ action: AgentAction, _ permission: AgentPermission) -> String {
        switch permission {
        case .deny: "The CLI mode of this connection denies it."
        case .allow: "The CLI mode of this connection allows it without asking you."
        case .ask where levels.contains(action): "Approves up to \(action.displayName)."
        case .ask: action < level ? "Included." : "This request can only be approved alone."
        }
    }
}

/// The others take the color away from what is disabled, and here what comes with the level is disabled too.
private struct SegmentStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.7 : 1) }
}
