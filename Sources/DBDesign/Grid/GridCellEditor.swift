import AppKit
import DBCore

/// The field that opens over a cell. It grows for long text, keeps line breaks (⌥Return adds one) and says whether the result
/// is NULL or an empty text.
final class GridCellEditor: NSView, NSTextViewDelegate {
    enum Ending: Equatable {
        case commit, commitAndNext, commitAndPrevious, cancel, setNull
    }

    let cell: GridCell
    /// Returns false to keep the editor open.
    var onEnd: ((Ending) -> Bool)?

    private let initialText: String?
    private(set) var isModified = false
    private let textView: FieldTextView
    private let scrollView = NSScrollView()
    private let errorView = ErrorLabel()
    private var cellFrame = NSRect.zero
    private var isEnding = false
    /// Typing here must not be undone from the rest of the window.
    private let undo = UndoManager()

    private static let maximumWidth: CGFloat = 480, maximumLines: CGFloat = 8, border: CGFloat = 2

    /// A longer text would stop the window while it is laid out.
    private static let maximumLength = 100_000

    init(cell: GridCell, value: DBValue?, columnName: String) {
        self.cell = cell
        let isTooLong = switch value {
        case .text(let text), .json(let text): text.utf8.count > Self.maximumLength
        case .bytes(let data): data.count > Self.maximumLength / 2
        default: false
        }
        let text = isTooLong ? GridCellText(value).text : value?.displayText
        initialText = text
        textView = FieldTextView(usingTextLayoutManager: false)
        super.init(frame: .zero)
        textView.font = Typography.data
        textView.textColor = Palette.text.nsColor
        textView.string = text ?? ""
        textView.placeholder = text == nil ? "NULL" : "Empty text"
        textView.setUp()
        textView.isEditable = !isTooLong
        textView.delegate = self
        textView.setAccessibilityLabel(columnName)
        textView.onSetNull = { [weak self] in self?.end(.setNull) }
        textView.onResign = { [weak self] in self?.end(.commit) ?? true }
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        errorView.isHidden = true
        addSubview(scrollView)
        addSubview(errorView)
        if isTooLong { showError("This value is too long to edit in the grid.") }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    var text: String { textView.string }
    /// Opening NULL and leaving without typing keeps it NULL.
    var hasChanges: Bool { initialText == nil ? isModified : text != initialText }

    func focus() {
        window?.makeFirstResponder(textView)
        textView.selectAll(nil)
    }

    func showError(_ message: String) {
        errorView.message = message
        errorView.isHidden = false
        place(over: cellFrame)
    }

    /// Asks the owner to close the editor. Leaving the field while it closes does not ask again.
    @discardableResult
    func end(_ ending: Ending) -> Bool {
        guard !isEnding, let onEnd else { return true }
        isEnding = true
        defer { isEnding = false }
        return onEnd(ending)
    }

    // MARK: Layout

    /// Covers the cell, and more if the text needs it, without leaving the visible part of the table.
    func place(over cellFrame: NSRect) {
        self.cellFrame = cellFrame
        let visible = superview?.visibleRect ?? .infinite
        let available = max(min(Self.maximumWidth, visible.width), cellFrame.width)
        let natural = textView.naturalWidth
        let width = min(max(cellFrame.width, natural), available)
        let lines = textView.lineCount(forWidth: width)
        let height = max(cellFrame.height, min(CGFloat(lines), Self.maximumLines) * FieldTextView.lineHeight + 2 * FieldTextView.verticalInset)
        let errorHeight = errorView.isHidden ? 0 : errorView.height(forWidth: max(width, 240))
        let totalWidth = errorView.isHidden ? width : max(width, 240)
        let x = max(min(cellFrame.minX, visible.maxX - totalWidth), visible.minX)
        var y = cellFrame.minY
        if y + height + errorHeight > visible.maxY { y = max(visible.maxY - height - errorHeight, visible.minY) }
        frame = NSRect(x: x, y: y, width: totalWidth, height: height + errorHeight)
        scrollView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        textView.setFrameSize(NSSize(width: width, height: max(height, CGFloat(lines) * FieldTextView.lineHeight + 2 * FieldTextView.verticalInset)))
        errorView.frame = NSRect(x: 0, y: height, width: totalWidth, height: errorHeight)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let field = scrollView.frame
        Palette.surface.nsColor.setFill()
        field.fill()
        let ring = NSBezierPath(rect: field.insetBy(dx: Self.border / 2, dy: Self.border / 2))
        ring.lineWidth = Self.border
        (errorView.isHidden ? NSColor.controlAccentColor : Palette.danger.nsColor).setStroke()
        ring.stroke()
    }

    // MARK: Text

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        isModified = true
        textView.placeholder = "Empty text"
        errorView.isHidden = true
        place(over: cellFrame)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline): end(.commit)
        case #selector(insertTab): end(.commitAndNext)
        case #selector(insertBacktab): end(.commitAndPrevious)
        case #selector(cancelOperation): end(.cancel)
        default: return false
        }
        return true
    }
}

private final class FieldTextView: NSTextView {
    static let lineHeight: CGFloat = 16, verticalInset: CGFloat = 4

    var placeholder = "" { didSet { needsDisplay = true } }
    var onSetNull: (() -> Void)?
    /// Returns false to keep the focus.
    var onResign: (() -> Bool)?

    func setUp() {
        isRichText = false
        importsGraphics = false
        drawsBackground = false
        allowsUndo = true
        disableSubstitutions()
        isVerticallyResizable = true
        textContainerInset = NSSize(width: 0, height: Self.verticalInset)
        textContainer?.lineFragmentPadding = GridCellView.inset
        textContainer?.widthTracksTextView = true
    }

    /// Width of the longest line, up to some limit: measuring all of a very long text would take too long.
    var naturalWidth: CGFloat {
        let sample = String(String.UnicodeScalarView(string.unicodeScalars.prefix(4000)))
        let width = (sample as NSString).size(withAttributes: [.font: Typography.data]).width
        return ceil(width) + 2 * GridCellView.inset + 4
    }

    func lineCount(forWidth width: CGFloat) -> Int {
        guard let layoutManager, let textContainer else { return 1 }
        setFrameSize(NSSize(width: width, height: frame.height))
        // Eight lines are enough to know the height of the editor.
        layoutManager.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: width, height: 20 * Self.lineHeight), in: textContainer)
        let height = layoutManager.usedRect(for: textContainer).height
        return max(Int((height / Self.lineHeight).rounded()), 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        (placeholder as NSString).draw(at: NSPoint(x: GridCellView.inset, y: Self.verticalInset), withAttributes: [
            .font: Typography.dataItalic, .foregroundColor: Palette.textSecondary.nsColor])
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, GridController.isSetNullShortcut(event) {
            onSetNull?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func resignFirstResponder() -> Bool {
        guard onResign?() ?? true else { return false }
        return super.resignFirstResponder()
    }
}

private final class ErrorLabel: NSView {
    var message = "" { didSet { needsDisplay = true; setAccessibilityLabel(message) } }

    private var text: NSAttributedString {
        NSAttributedString(string: message, attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: Palette.danger.nsColor])
    }

    override var isFlipped: Bool { true }

    func height(forWidth width: CGFloat) -> CGFloat {
        let size = NSSize(width: width - 2 * Spacing.small, height: .greatestFiniteMagnitude)
        return ceil(text.boundingRect(with: size, options: .usesLineFragmentOrigin).height) + 2 * Spacing.xSmall
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.surface.nsColor.setFill()
        bounds.fill()
        Palette.danger.tint.nsColor.setFill()
        bounds.fill(using: .sourceOver)
        text.draw(with: bounds.insetBy(dx: Spacing.small, dy: Spacing.xSmall), options: .usesLineFragmentOrigin)
    }
}
