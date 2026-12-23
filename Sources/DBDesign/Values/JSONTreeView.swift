import SwiftUI

/// JSON as an outline that opens and closes.
struct JSONTreeView: View {
    private let outline: JSONOutline
    @State private var collapsed: Set<Int>
    @State private var selection: Int?

    /// Small documents start open. In large ones only the first levels are.
    private static let openNodes = 300

    init(outline: JSONOutline) {
        self.outline = outline
        var collapsed: Set<Int> = []
        if outline.nodes.count > Self.openNodes {
            collapsed = Set(outline.nodes.indices.filter { outline.nodes[$0].isContainer && outline.nodes[$0].depth >= 1 })
        }
        _collapsed = State(initialValue: collapsed)
    }

    var body: some View {
        List(visibleNodes, id: \.self, selection: $selection) { index in
            row(index)
                .listRowInsets(EdgeInsets(top: 0, leading: Spacing.xSmall, bottom: 0, trailing: Spacing.small))
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 20)
        .scrollContentBackground(.hidden)
        .onKeyPress(.leftArrow) { setCollapsed(true) }
        .onKeyPress(.rightArrow) { setCollapsed(false) }
        .copyable(selection.map { [copiedText($0)] } ?? [])
    }

    private var visibleNodes: [Int] {
        var visible: [Int] = []
        var index = 0
        while index < outline.nodes.count {
            visible.append(index)
            index = collapsed.contains(index) ? outline.nodes[index].end : index + 1
        }
        return visible
    }

    private func setCollapsed(_ isCollapsed: Bool) -> KeyPress.Result {
        guard let selection, outline.nodes[selection].childCount > 0 else { return .ignored }
        if isCollapsed { collapsed.insert(selection) } else { collapsed.remove(selection) }
        return .handled
    }

    private func toggle(_ index: Int) { if collapsed.remove(index) == nil { collapsed.insert(index) } }

    /// Simple texts without quotes, everything else as JSON.
    private func copiedText(_ index: Int) -> String { outline.text(of: outline.nodes[index].source) }

    private func row(_ index: Int) -> some View {
        let node = outline.nodes[index]
        return HStack(spacing: Spacing.xSmall) {
            Button { toggle(index) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(collapsed.contains(index) ? 0 : 90))
                    .rowForeground(Palette.textSecondary)
                    .frame(width: 16, height: 20)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .opacity(node.childCount > 0 ? 1 : 0)
            .disabled(node.childCount == 0)
            .accessibilityLabel(collapsed.contains(index) ? "Expand" : "Collapse")
            NodeText(node: node, outline: outline).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(Typography.dataFont)
        // Deeper levels stop moving to the right, or they would leave the panel.
        .padding(.leading, CGFloat(min(node.depth, 24)) * 14)
        .frame(height: 20)
        .contentShape(.rect)
        .contextMenu {
            Button("Copy value") { NSPasteboard.general.copy(copiedText(index)) }
            if let key = node.key { Button("Copy key") { NSPasteboard.general.copy(outline.text(of: key)) } }
        }
        .accessibilityElement(children: .combine)
    }
}

/// `name: value`. The colours are part of the text, so over the accent colour of a selected row it has a single one.
private struct NodeText: View {
    @Environment(\.backgroundProminence) private var prominence
    let node: JSONOutline.Node
    let outline: JSONOutline

    var body: some View { Text("\(name)\(value)") }

    private func color(_ color: ThemeColor) -> AnyShapeStyle { prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(color) }

    private var name: Text {
        if let key = node.key {
            let name = Text(GridCellText.singleLine(outline.text(of: key, limit: 200))).foregroundStyle(color(Palette.text)).fontWeight(.medium)
            return Text("\(name)\(Text(": ").foregroundStyle(color(Palette.textSecondary)))")
        }
        return node.depth > 0 ? Text("\(node.position): ").foregroundStyle(color(Palette.textSecondary)) : Text("")
    }

    private var value: Text {
        switch node.kind {
        case .object: Text(node.childCount == 0 ? "{}" : "{ \(node.childCount.formatted()) }").foregroundStyle(color(Palette.textSecondary))
        case .array: Text(node.childCount == 0 ? "[]" : "[ \(node.childCount.formatted()) ]").foregroundStyle(color(Palette.textSecondary))
        case .string: Text("\"\(GridCellText.singleLine(outline.text(of: node.source, limit: 400)))\"").foregroundStyle(color(Palette.string))
        case .number: Text(GridCellText.singleLine(outline.text(of: node.source))).foregroundStyle(color(Palette.number))
        case .bool: Text(outline.text(of: node.source)).foregroundStyle(color(Palette.keyword))
        case .null: Text("null").foregroundStyle(color(Palette.textSecondary)).italic()
        }
    }
}

extension NSPasteboard {
    func copy(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }
}
