import SwiftUI

/// Colours of our own lose their contrast on the accent colour of a selected row. A list only says that a row has that background to
/// the views inside of the row, so the row itself cannot read `backgroundProminence`.
extension View {
    /// The colour, or the one that texts have in a selected row.
    public func rowForeground(_ style: some ShapeStyle) -> some View { modifier(RowForeground(style: AnyShapeStyle(style))) }

    /// For something with a background of its own, such as a badge: keeps the usual one under it.
    public func rowBacking(in shape: some Shape) -> some View { modifier(RowBacking(shape: shape)) }
}

private struct RowForeground: ViewModifier {
    @Environment(\.backgroundProminence) private var prominence
    let style: AnyShapeStyle
    func body(content: Content) -> some View { content.foregroundStyle(prominence == .increased ? AnyShapeStyle(.primary) : style) }
}

private struct RowBacking<S: Shape>: ViewModifier {
    @Environment(\.backgroundProminence) private var prominence
    let shape: S
    func body(content: Content) -> some View { content.background(prominence == .increased ? AnyShapeStyle(Palette.surface) : AnyShapeStyle(.clear), in: shape) }
}
