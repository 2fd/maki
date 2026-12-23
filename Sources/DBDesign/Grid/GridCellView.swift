import AppKit
import DBCore

/// One cell. It draws its text itself: text fields would make scrolling several times slower.
final class GridCellView: NSTableCellView {
    struct Model: Equatable {
        var content: GridCellText
        var columnName: String
        var isRightAligned = false
        var isEdited = false
        var isDeleted = false
        var isFocused = false
    }

    static let identifier = NSUserInterfaceItemIdentifier("cell")
    static let inset: CGFloat = 8

    private(set) var model = Model(content: GridCellText(nil), columnName: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ new: Model) {
        guard new != model else { return }
        model = new
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { needsDisplay = true } } }

    override func accessibilityLabel() -> String? { model.columnName }
    override func accessibilityValue() -> Any? { model.content.spoken }

    override func draw(_ dirtyRect: NSRect) {
        let isEmphasized = backgroundStyle == .emphasized
        if model.isEdited {
            (isEmphasized ? NSColor.white.withAlphaComponent(0.22) : Palette.warning.tint.nsColor).setFill()
            bounds.fill()
        }
        (isEmphasized ? NSColor.white.withAlphaComponent(0.25) : Palette.separator.nsColor).setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        if !model.content.text.isEmpty { drawText(isEmphasized: isEmphasized) }
        if model.isFocused {
            let ring = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 2
            (isEmphasized ? NSColor.white : Palette.outline.nsColor).setStroke()
            ring.stroke()
        }
    }

    private func drawText(isEmphasized: Bool) {
        let isPlaceholder = model.content.style != .value
        let font = isPlaceholder ? Typography.dataItalic : Typography.data
        let color = isEmphasized ? NSColor.white.withAlphaComponent(isPlaceholder ? 0.85 : 1)
            : (isPlaceholder || model.isDeleted ? Palette.textSecondary : Palette.text).nsColor
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color,
                                                         .paragraphStyle: model.isRightAligned ? Self.trailing : Self.leading]
        if model.isDeleted { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        let height = (font.ascender - font.descender).rounded(.up)
        let frame = NSRect(x: Self.inset, y: ((bounds.height - height) / 2).rounded(.down), width: bounds.width - 2 * Self.inset, height: height)
        (model.content.text as NSString).draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    private static let leading = style(.left), trailing = style(.right)

    private static func style(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return style
    }

    /// Width that shows the whole text.
    static func width(for content: GridCellText) -> CGFloat {
        let font = content.style == .value ? Typography.data : Typography.dataItalic
        return ceil((content.text as NSString).size(withAttributes: [.font: font]).width) + 2 * inset + 2
    }
}

final class GridRowView: NSTableRowView {
    /// The row numbers have the same emphasis as the selection.
    var onEmphasisChange: (() -> Void)?
    override var isEmphasized: Bool { didSet { if isEmphasized != oldValue { onEmphasisChange?() } } }

    var status: GridRowStatus? { didSet { if status != oldValue { needsDisplay = true } } }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        let color: ThemeColor? = switch status {
        case .inserted: Palette.success
        case .deleted: Palette.danger
        case .edited, nil: nil
        }
        guard let color else { return }
        color.tint.nsColor.setFill()
        dirtyRect.fill(using: .sourceOver)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        (isEmphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).setFill()
        bounds.fill()
    }

    override func accessibilityLabel() -> String? {
        switch status {
        case .inserted: "New row"
        case .edited: "Edited row"
        case .deleted: "Deleted row"
        case nil: super.accessibilityLabel()
        }
    }
}
