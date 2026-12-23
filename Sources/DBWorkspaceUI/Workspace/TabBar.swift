import DBDesign
import SwiftUI

/// The open tabs (WIN-4). A preview tab has its name in italics; double-click keeps it.
struct TabBar: View {
    @Environment(WorkspaceModel.self) private var workspace

    static let height: CGFloat = 32

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(workspace.tabs) { tab in
                        TabItem(tab: tab, isSelected: tab.id == workspace.selectedTabID).id(tab.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .onChange(of: workspace.selectedTabID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .frame(height: Self.height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceBar)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs")
    }
}

private struct TabItem: View {
    @Environment(WorkspaceModel.self) private var workspace
    let tab: WorkspaceTab
    let isSelected: Bool
    @State private var isHovered = false

    private var changeCount: Int { tab.model.unsavedChangeCount }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: tab.model.symbol)
                .font(.system(size: 11))
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Palette.textSecondary))
            Text(tab.model.title)
                .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                .italic(tab.isPreview)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(isSelected ? Palette.text : Palette.textSecondary)
            closeButton
        }
        .padding(.leading, Spacing.medium)
        .padding(.trailing, 6)
        .frame(maxWidth: 220, maxHeight: .infinity)
        .background(isSelected ? Palette.surface.color : isHovered ? Palette.outline.color.opacity(0.1) : .clear)
        .overlay(alignment: .trailing) { Hairline(axis: .vertical) }
        // Over the line of the bar: the selected tab continues into its content.
        .overlay(alignment: .bottom) { if isSelected { Rectangle().fill(Palette.surface).frame(height: 1) } }
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        // Selecting cannot wait to know if a second click comes.
        .simultaneousGesture(TapGesture(count: 2).onEnded { tab.pin() })
        .simultaneousGesture(TapGesture().onEnded { workspace.selectTab(tab.id) })
        .help(tab.model.detail)
        .contextMenu { menu }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tab.model.detail)
        .accessibilityValue(changeCount == 0 ? "" : changeCount == 1 ? "1 change not saved" : "\(changeCount) changes not saved")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { workspace.selectTab(tab.id) }
        .accessibilityAction(named: "Close tab") { workspace.closeTabs([tab.id]) }
    }

    /// A dot instead of the cross says that there are changes to save.
    private var closeButton: some View {
        Button { workspace.closeTabs([tab.id]) } label: {
            ZStack {
                if changeCount > 0, !isHovered {
                    Circle().fill(Palette.warning).frame(width: 7, height: 7)
                } else {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).opacity(isSelected || isHovered ? 1 : 0)
                }
            }
            .frame(width: 18, height: 18)
        }
        .buttonStyle(TabCloseStyle())
        .help("Close tab")
    }

    @ViewBuilder private var menu: some View {
        if tab.isPreview {
            Button("Keep open") { tab.pin() }
            Divider()
        }
        Button("Close tab") { workspace.closeTabs([tab.id]) }
        Button("Close other tabs") { workspace.closeTabs(Set(workspace.tabs.map(\.id)).subtracting([tab.id])) }.disabled(workspace.tabs.count < 2)
        Button("Close all tabs") { workspace.closeTabs(Set(workspace.tabs.map(\.id))) }
    }
}

private struct TabCloseStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Palette.textSecondary)
            .background(Palette.outline.color.opacity(configuration.isPressed ? 0.35 : isHovered ? 0.2 : 0), in: .rect(cornerRadius: 4))
            .contentShape(.rect)
            .onHover { isHovered = $0 }
    }
}
