import DBCore
import DBDesign
import SwiftUI

/// All the services in sight, because the choice changes the rest of the form (SVC-1).
struct ServicePicker: View {
    @Binding var kind: ServiceKind

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: Spacing.xSmall), count: 5)

    var body: some View {
        LazyVGrid(columns: Self.columns, spacing: Spacing.xSmall) {
            ForEach(ServiceKind.allCases) { option in
                Button { kind = option } label: { ServiceTile(kind: option, isSelected: option == kind) }.buttonStyle(.plain)
            }
        }
        .accessibilityRepresentation {
            Picker("Service", selection: $kind) { ForEach(ServiceKind.allCases) { Text($0.displayName).tag($0) } }
        }
    }
}

/// Only the chosen one has a frame: nine of them would be the loudest part of the form.
private struct ServiceTile: View {
    let kind: ServiceKind
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: Spacing.xSmall) {
            EngineIcon(kind, size: 24)
            Text(kind.displayName).font(.system(size: 11, weight: isSelected ? .semibold : .regular)).foregroundStyle(Palette.text).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.small)
        .background(background, in: .rect(cornerRadius: Metrics.cornerRadius))
        .overlay { if isSelected { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(.tint, lineWidth: 1.5) } }
        .contentShape(.rect)
        .onHover { isHovered = $0 }
    }

    private var background: AnyShapeStyle {
        isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : isHovered ? AnyShapeStyle(Palette.surfaceAlternate) : AnyShapeStyle(.clear)
    }
}
