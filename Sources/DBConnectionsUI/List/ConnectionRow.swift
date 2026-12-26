import DBCore
import DBDesign
import SwiftUI

/// One connection: what it is, how careful to be, and what agents can do.
struct ConnectionRow: View {
    let connection: ConnectionConfig
    let isSelected: Bool

    var body: some View {
        HStack(spacing: Spacing.medium) {
            EngineIcon(connection.serviceKind, size: 28).background(backing, in: .rect(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(connection.name).font(.system(size: 13, weight: .semibold))
                    if connection.color != .gray {
                        Circle().fill(connection.color.themeColor).frame(width: 8, height: 8).padding(2).background(backing, in: .circle)
                    }
                }
                SecondaryText { Text(connection.address).truncationMode(.middle) }
            }
            .lineLimit(1)
            Spacer(minLength: Spacing.small)
            if connection.agentAccess.isDangerous { DangerousBadge().background(backing, in: .capsule) }
            EnvironmentBadge(connection.environment).fixedSize().background(backing, in: .capsule).frame(width: 110, alignment: .leading)
            SecondaryText(color: connection.agentAccess.canChange ? Palette.warning : Palette.textSecondary) {
                HStack(spacing: 6) {
                    Image(systemName: connection.agentAccess.symbol).frame(width: 16)
                    Text(connection.agentAccess.shortName)
                }
            }
            .frame(width: 92, alignment: .leading)
            .help("CLI mode. \(connection.agentAccess.explanation)")
        }
        .padding(.vertical, Spacing.xSmall)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(connection.name)
        .accessibilityValue([connection.serviceKind.displayName, connection.address, connection.environment.displayName,
                             "CLI mode: \(connection.agentAccess.summary)\(connection.agentAccess.isDangerous ? ", dangerous" : "")"].joined(separator: ", "))
    }

    /// Coloured labels lose their contrast on the background of a selected row, so there they keep the usual one.
    private var backing: AnyShapeStyle { isSelected ? AnyShapeStyle(Palette.surface) : AnyShapeStyle(.clear) }
}

/// Supporting text.
private struct SecondaryText<Content: View>: View {
    var color = Palette.textSecondary
    @ViewBuilder let content: Content

    var body: some View {
        content
            .font(.system(size: 11))
            .rowForeground(color)
    }
}

extension AgentAccess {
    fileprivate var shortName: String {
        switch highest {
        case nil: "CLI off"
        case .read: "CLI reads"
        case .update: "CLI updates"
        case .delete: "CLI deletes"
        }
    }

    fileprivate var symbol: String { highest?.symbol ?? "nosign" }
}
