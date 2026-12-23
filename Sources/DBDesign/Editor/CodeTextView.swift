import AppKit

/// The text view of the editor and of the read-only viewers.
///
/// It uses TextKit 1 on purpose: temporary attributes colour text without a new layout, which TextKit 2 lacks, and it also
/// draws into a bitmap when the view is offscreen.
final class CodeTextView: NSTextView {
    /// Drawn behind the text, in order and without overlaps.
    var decorations: [Decoration] = [] {
        didSet { if decorations != oldValue { needsDisplay = true } }
    }
    var highlightsCurrentLine = false
    /// The text without copying it. `string` copies all of it on each use.
    var source: NSString { textStorage?.mutableString ?? "" }
    var isFocusedOnAppear = false
    /// Line breaks that are not part of the text, in order. See `LaidOutText`.
    var softBreaks: [Int] = []

    struct Decoration: Equatable {
        enum Style: Equatable { case bracket, error, code }
        var range: NSRange
        var style: Style
    }

    /// Text that the user typed, after it is in place.
    var onType: ((String) -> Void)?
    var onComplete: (() -> Void)?
    /// Returns true when it handled the shortcut. Only called while the view has the focus.
    var onKeyEquivalent: ((NSEvent) -> Bool)?

    private let codeLayout: CodeLayoutManager
    /// Height of a row on screen. A line that wraps has several.
    var rowHeight: CGFloat { codeLayout.lineHeight }

    init(lineHeight: CGFloat) {
        let storage = NSTextStorage()
        codeLayout = CodeLayoutManager()
        codeLayout.lineHeight = lineHeight
        codeLayout.allowsNonContiguousLayout = true
        storage.addLayoutManager(codeLayout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = Spacing.small
        container.widthTracksTextView = true
        codeLayout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)

        isRichText = false
        importsGraphics = false
        drawsBackground = true
        backgroundColor = Palette.surface.nsColor
        textContainerInset = NSSize(width: 0, height: Spacing.small)
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        autoresizingMask = [.width]
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        disableSubstitutions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setFont(_ font: NSFont, tabWidth: Int) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = []
        paragraph.defaultTabInterval = font.advance(of: " ") * CGFloat(max(tabWidth, 1))
        // Statements read from left to right whatever their first letter is.
        paragraph.baseWritingDirection = .leftToRight
        defaultParagraphStyle = paragraph
        codeLayout.lineHeight = Self.lineHeight(of: font)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Palette.text.nsColor, .paragraphStyle: paragraph]
        typingAttributes = attributes
        self.font = font
        textStorage?.addAttributes(attributes, range: NSRange(location: 0, length: textStorage?.length ?? 0))
    }

    static func lineHeight(of font: NSFont) -> CGFloat { ((font.ascender - font.descender + font.leading) * 1.3).rounded(.up) }

    var wrapsLines = true {
        didSet {
            guard wrapsLines != oldValue, let textContainer else { return }
            textContainer.widthTracksTextView = wrapsLines
            isHorizontallyResizable = !wrapsLines
            autoresizingMask = wrapsLines ? [.width] : []
            let width = wrapsLines ? (enclosingScrollView?.contentSize.width ?? frame.width) : CGFloat.greatestFiniteMagnitude
            textContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
            if wrapsLines { setFrameSize(NSSize(width: width, height: frame.height)) }
        }
    }

    // MARK: Input

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isFocusedOnAppear, window != nil else { return }
        isFocusedOnAppear = false
        focusSoon()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onType?((string as? NSAttributedString)?.string ?? string as? String ?? "")
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard !softBreaks.isEmpty, type == .string else { return super.writeSelection(to: pasteboard, type: type) }
        return pasteboard.setString(selectedText, forType: .string)
    }

    /// The selection as it is in the source.
    var selectedText: String {
        let selection = selectedRange()
        let text = NSMutableString(string: source.substring(with: selection))
        for offset in softBreaks.reversed() where NSLocationInRange(offset, selection) {
            text.deleteCharacters(in: NSRange(location: offset - selection.location, length: 1))
        }
        return text as String
    }

    override func complete(_ sender: Any?) { if let onComplete { onComplete() } }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        return onKeyEquivalent?(event) == true || performFindShortcut(event) || super.performKeyEquivalent(with: event)
    }

    /// The find bar also has to work when the app has no Find menu.
    private func performFindShortcut(_ event: NSEvent) -> Bool {
        let action: NSTextFinder.Action? = switch (event.charactersIgnoringModifiers?.lowercased(), event.shortcutModifiers) {
        case ("f", .command): .showFindInterface
        case ("f", [.command, .option]) where isEditable: .showReplaceInterface
        case ("g", .command): .nextMatch
        case ("g", [.command, .shift]): .previousMatch
        default: nil
        }
        guard let action else { return false }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
        return true
    }

    // MARK: Drawing

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        if highlightsCurrentLine, selectedRange().length == 0, let line = currentLineRect, line.intersects(rect) {
            Palette.surfaceAlternate.nsColor.setFill()
            line.fill()
        }
        guard let visible = characters(in: rect) else { return }
        var index = decorations.partitioningIndex { NSMaxRange($0.range) > visible.location }
        while index < decorations.count, decorations[index].range.location < NSMaxRange(visible) {
            for frame in frames(of: decorations[index].range) { draw(decorations[index].style, in: frame) }
            index += 1
        }
    }

    private func draw(_ style: Decoration.Style, in frame: NSRect) {
        switch style {
        case .bracket:
            let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 1.5), xRadius: 2, yRadius: 2)
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.6).setStroke()
            path.stroke()
        case .code:
            Palette.warning.tint.nsColor.setFill()
            NSBezierPath(roundedRect: frame.insetBy(dx: 0, dy: 1), xRadius: 3, yRadius: 3).fill()
        case .error:
            Palette.danger.tint.nsColor.setFill()
            frame.fill()
            Palette.danger.nsColor.setFill()
            NSRect(x: frame.minX, y: frame.maxY - 2, width: frame.width, height: 2).fill()
        }
    }

    func characters(in rect: NSRect) -> NSRange? {
        guard let layoutManager, let textContainer else { return nil }
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y), in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    /// The whole width of the line with the cursor, even if it wraps.
    private var currentLineRect: NSRect? {
        guard let layoutManager else { return nil }
        let text = source
        let paragraph = text.lineRange(for: NSRange(location: min(selectedRange().location, text.length), length: 0))
        let rect: NSRect
        if paragraph.length == 0 || paragraph.location == text.length {
            rect = layoutManager.extraLineFragmentRect
        } else {
            let glyphs = layoutManager.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            let first = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let last = layoutManager.lineFragmentRect(forGlyphAt: max(NSMaxRange(glyphs) - 1, glyphs.location), effectiveRange: nil)
            rect = first.union(last)
        }
        return NSRect(x: 0, y: rect.minY + textContainerOrigin.y, width: bounds.width, height: rect.height)
    }

    /// One frame per line that the range covers.
    private func frames(of range: NSRange) -> [NSRect] {
        guard let layoutManager, let textContainer, NSMaxRange(range) <= source.length else { return [] }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var frames: [NSRect] = []
        layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { rect, _ in
            frames.append(rect)
        }
        return frames.map { $0.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y) }
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if highlightsCurrentLine { needsDisplay = true }
    }
}

/// Gives every line the same height, also when it has emoji or letters of another font.
final class CodeLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var lineHeight: CGFloat = 16

    override init() {
        super.init()
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        let natural = lineFragmentRect.pointee.height
        lineFragmentRect.pointee.size.height = lineHeight
        lineFragmentUsedRect.pointee.size.height = lineHeight
        baselineOffset.pointee += (lineHeight - natural) / 2
        return true
    }

    override func setExtraLineFragmentRect(_ fragmentRect: NSRect, usedRect: NSRect, textContainer container: NSTextContainer) {
        var fragment = fragmentRect, used = usedRect
        fragment.size.height = lineHeight
        used.size.height = lineHeight
        super.setExtraLineFragmentRect(fragment, usedRect: used, textContainer: container)
    }
}

extension NSTextView {
    /// The text has to stay exactly as typed: a curly quote or a long dash breaks a statement and changes data.
    func disableSubstitutions() {
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        writingToolsBehavior = .none
    }
}

extension NSEvent {
    var shortcutModifiers: NSEvent.ModifierFlags { modifierFlags.intersection([.command, .shift, .option, .control]) }
}

extension NSFont {
    @MainActor func advance(of text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: self]).width }
}
