import AppKit
import DBLanguage

/// A coloured piece of text, in UTF-16 offsets.
struct ColoredSpan: Sendable, Equatable {
    var range: Range<Int>
    var color: ThemeColor

    init(range: Range<Int>, color: ThemeColor) {
        self.range = range
        self.color = color
    }

    init(_ token: HighlightToken) { self.init(range: token.range, color: Palette.syntax(token.kind)) }
}

/// A text view with line numbers and syntax colours. The editor and the viewers are built on it.
final class CodeView: NSView {
    let textView: CodeTextView
    let scrollView = NSScrollView()
    let gutter: LineNumberGutter
    /// Called when the visible part or the size of the text changes.
    var onViewportChange: (() -> Void)?

    private(set) var lines = LineIndex()
    private var spans: [ColoredSpan] = []
    /// Characters that already have their colours.
    private var painted = 0..<0

    init(font: NSFont, tabWidth: Int = 4) {
        textView = CodeTextView(lineHeight: CodeTextView.lineHeight(of: font))
        gutter = LineNumberGutter()
        super.init(frame: .zero)
        textView.setFont(font, tabWidth: tabWidth)
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Palette.surface.nsColor
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        addSubview(scrollView)
        addSubview(gutter)
        gutter.codeView = self
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        center.addObserver(self, selector: #selector(viewportChanged), name: NSView.frameDidChangeNotification, object: scrollView.contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = min(gutter.fittingWidth, bounds.width)
        gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        scrollView.frame = NSRect(x: width, y: 0, width: bounds.width - width, height: bounds.height)
        if textView.wrapsLines, textView.frame.width != scrollView.contentSize.width {
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
        }
    }

    // MARK: Text

    /// Shows a text that the user cannot change.
    func show(_ text: LaidOutText, attributed: NSAttributedString? = nil) {
        textView.softBreaks = text.softBreaks
        textView.textStorage?.setAttributedString(attributed ?? NSAttributedString(string: text.text, attributes: textView.typingAttributes))
        textDidChange()
        textView.scroll(.zero)
    }

    /// Call after every change of the text.
    func textDidChange() {
        lines = LineIndex(textView.source.units(), softBreaks: textView.softBreaks)
        gutter.lineCount = lines.count
        needsLayout = true
        gutter.needsDisplay = true
    }

    /// The colours of the whole text, in order and without overlaps.
    func setSpans(_ spans: [ColoredSpan]) {
        self.spans = spans
        painted = 0..<0
        paintVisibleText()
    }

    @objc private func viewportChanged() {
        paintVisibleText()
        gutter.needsDisplay = true
        onViewportChange?()
    }

    /// Colours what is on screen and a margin around it, so that long texts cost the same as short ones.
    private func paintVisibleText() {
        guard let layoutManager = textView.layoutManager else { return }
        let visible = visibleCharacters
        if visible.isEmpty || (painted.lowerBound <= visible.lowerBound && visible.upperBound <= painted.upperBound) { return }
        let length = textView.source.length
        let margin = max(visible.count, 2000)
        let range = max(visible.lowerBound - margin, 0)..<min(visible.upperBound + margin, length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(range))
        var index = spans.partitioningIndex { $0.range.upperBound > range.lowerBound }
        while index < spans.count, spans[index].range.lowerBound < range.upperBound {
            let span = spans[index].range.clamped(to: 0..<length)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: spans[index].color.nsColor, forCharacterRange: NSRange(span))
            index += 1
        }
        painted = range
    }

    var visibleCharacters: Range<Int> {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return 0..<0 }
        let rect = textView.visibleRect.offsetBy(dx: -textView.textContainerOrigin.x, dy: -textView.textContainerOrigin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: container)
        return Range(layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) ?? 0..<0
    }

    /// Height that shows the whole text at some width.
    func contentHeight(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return 0 }
        setFrameSize(NSSize(width: width, height: max(frame.height, 1)))
        needsLayout = true
        layoutSubtreeIfNeeded()
        layoutManager.ensureLayout(for: container)
        return ceil(layoutManager.usedRect(for: container).height + 2 * textView.textContainerInset.height)
    }
}

extension NSString {
    func units() -> [UInt16] {
        var units = [UInt16](repeating: 0, count: length)
        getCharacters(&units, range: NSRange(location: 0, length: length))
        return units
    }
}

/// Line numbers next to a `CodeView`. Lines that wrap have one number.
final class LineNumberGutter: NSView {
    fileprivate weak var codeView: CodeView?
    var lineCount = 1
    var currentLine: Int? { didSet { if currentLine != oldValue { needsDisplay = true } } }
    /// A line with an error, and what the server said.
    var errorLine: (line: Int, message: String)? {
        didSet {
            toolTip = errorLine?.message
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }

    var fittingWidth: CGFloat {
        let digits = max(String(lineCount).count, 2)
        return ceil(CGFloat(digits) * Typography.gutter.advance(of: "0")) + 2 * Spacing.small + Spacing.xSmall
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.surface.nsColor.setFill()
        bounds.fill()
        guard let codeView, let layoutManager = codeView.textView.layoutManager else { return }
        let textView = codeView.textView
        let clip = convert(codeView.scrollView.contentView.bounds, from: codeView.scrollView.contentView)
        NSBezierPath(rect: NSRect(x: 0, y: clip.minY, width: bounds.width, height: clip.height)).addClip()

        let length = textView.source.length
        let visible = codeView.visibleCharacters
        var line = codeView.lines.line(at: visible.lowerBound)
        while line < codeView.lines.count, codeView.lines.starts[line] <= visible.upperBound {
            let start = codeView.lines.starts[line]
            let fragment = start < length
                ? layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: start), effectiveRange: nil)
                : layoutManager.extraLineFragmentRect
            let top = convert(NSPoint(x: 0, y: fragment.minY + textView.textContainerOrigin.y), from: textView).y
            draw(line: line, in: NSRect(x: 0, y: top, width: bounds.width, height: fragment.height))
            line += 1
        }
    }

    private func draw(line: Int, in rect: NSRect) {
        let isError = errorLine?.line == line
        let isCurrent = currentLine == line
        if isError {
            Palette.danger.tint.nsColor.setFill()
            rect.fill()
        }
        let color = isError ? Palette.danger : isCurrent ? Palette.text : Palette.textSecondary
        let font = isError || isCurrent ? Typography.gutterEmphasized : Typography.gutter
        let text = NSAttributedString(string: String(line + 1), attributes: [.font: font, .foregroundColor: color.nsColor])
        let size = text.size()
        text.draw(at: NSPoint(x: rect.maxX - size.width - Spacing.small, y: rect.minY + ((rect.height - size.height) / 2).rounded()))
    }

    override func isAccessibilityElement() -> Bool { false }
}
