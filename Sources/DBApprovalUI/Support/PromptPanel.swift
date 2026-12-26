import AppKit
import SwiftUI

/// A panel over every app and space, full screen ones included, that takes the keyboard even if macOS does not let the app come to the
/// front (APR-1). It can be moved, but not out of the screen.
class PromptPanel: NSPanel, NSWindowDelegate {
    /// While a dialog of macOS is open. Both would be at the same level.
    private static let levelBelowDialogs = NSWindow.Level.floating

    private let focus: FocusKeeper
    /// Of each screen, without the menu bar and the Dock.
    private let areas: () -> [CGRect]
    private let onCancel: () -> Void
    private let onVisibilityChange: (Bool) -> Void
    private let onFrontChange: (Bool) -> Void
    private var isReportedVisible = false
    private var isReportedInFront = false

    /// - Parameters:
    ///   - content: decides its own size, and the panel follows it.
    ///   - title: only for VoiceOver, because the title bar is empty.
    ///   - areas: where the panel can be. The tests have a screen of their own.
    ///   - onCancel: Esc, ⌘W and ⌘.
    ///   - onVisibilityChange: whether any part of the panel can be seen. False too when the screen is locked or asleep.
    ///   - onFrontChange: whether the app is active and the panel has the keyboard, which the sensor inside of it needs.
    init(title: String, content: some View, focus: FocusKeeper = .shared, areas: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) },
         onCancel: @escaping () -> Void, onVisibilityChange: @escaping (Bool) -> Void, onFrontChange: @escaping (Bool) -> Void = { _ in }) {
        self.focus = focus
        self.areas = areas
        self.onCancel = onCancel
        self.onVisibilityChange = onVisibilityChange
        self.onFrontChange = onFrontChange
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        // An alert of the app must not leave a request without an answer.
        worksWhenModal = true
        isExcludedFromWindowsMenu = true
        isRestorable = false
        animationBehavior = .alertPanel
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(button)?.isHidden = true }
        setFloating(true)
        let host = NSHostingView(rootView: content.onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in self?.fit($0) })
        let size = host.fittingSize
        host.sizingOptions = []
        contentView = host
        fit(size)
        delegate = self
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(appActivityChanged), name: name, object: nil)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Over every app and space. Otherwise it is a normal window.
    var isFloating: Bool {
        get { level != .normal }
        set { if newValue != isFloating { setFloating(newValue) } }
    }

    /// Goes below the dialogs of macOS while `isAsking` is true. It is called again when something observable that it reads changes.
    func stayUnderDialogs(while isAsking: @escaping @MainActor () -> Bool) {
        let isAskingNow = withObservationTracking(isAsking) { [weak self] in
            Task { @MainActor in self?.stayUnderDialogs(while: isAsking) }
        }
        if isFloating { level = isAskingNow ? Self.levelBelowDialogs : .modalPanel }
    }

    private func setFloating(_ isFloating: Bool) {
        level = isFloating ? .modalPanel : .normal
        // A question must show even if the user hid the app.
        canHide = !isFloating
        collectionBehavior = isFloating ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle] : [.moveToActiveSpace]
    }

    /// Shows the panel on the screen where the user is working, a bit above the middle.
    func present() {
        contentView?.layoutSubtreeIfNeeded()
        if let area = NSScreen.main?.visibleFrame { setFrameOrigin(PanelPlacement.origin(for: frame.size, in: area)) }
        makeKeyAndOrderFront(nil)
        // The keyboard scrolls the statement. No button has the focus, so a key typed for another app does nothing.
        makeFirstResponder(contentView?.firstTextView)
        reportVisibility()
        // An app that the user hid would bring all its windows back.
        if isFloating, !NSApplication.shared.isHidden { focus.activate() }
    }

    // MARK: Keyboard

    /// Before anything else can use the key: Esc always denies (APR-6).
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where event.keyCode == 53 && event.modifierFlags.isDisjoint(with: [.command, .option, .control]): return onCancel()
        // By itself, a click in this kind of panel leaves the app behind.
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: focus.activate()
        default: break
        }
        super.sendEvent(event)
    }

    /// What a window does not use goes to the menu bar, also when the app is not in front: ⌘Q would quit this app instead of the one
    /// where the user was.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard isFloating, !modifiers.isDisjoint(with: [.command, .control]) else { return false }
        // The Edit menu does these in other windows. The second text is for keyboards without Latin letters.
        let keys = [event.charactersIgnoringModifiers, event.characters(byApplyingModifiers: .command)]
        switch event.specialKey {
        case .upArrow, .downArrow, .home, .end, .pageUp, .pageDown: (firstResponder as? NSTextView)?.keyDown(with: event)
        case _ where modifiers != .command: break
        case _ where keys.contains("c"): firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: self)
        case _ where keys.contains("a"): firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)), with: self)
        // Closing the window is an answer too.
        case _ where keys.contains(".") || keys.contains("w"): onCancel()
        default: break
        }
        return true
    }

    override func cancelOperation(_ sender: Any?) { onCancel() }

    // MARK: Size and place

    /// The top stays where it is, so that who asks and for what does not move while the user reads.
    private func fit(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != frame.size else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    func windowDidMove(_ notification: Notification) { keepOnScreen() }
    func windowDidResize(_ notification: Notification) { keepOnScreen() }
    func windowDidChangeOcclusionState(_ notification: Notification) { reportVisibility() }
    func windowDidBecomeKey(_ notification: Notification) { reportFront() }
    func windowDidResignKey(_ notification: Notification) { reportFront() }

    @objc func appActivityChanged() {
        // The app came because of this panel, or has nothing else that wants the keyboard.
        if isFloating, isVisible, !isKeyWindow, focus.isActive, focus.isActivating || NSApplication.shared.keyWindow == nil { makeKey() }
        reportFront()
    }

    private func keepOnScreen() {
        guard let allowed = PanelPlacement.clamped(frame, to: areas()), allowed.origin != frame.origin else { return }
        setFrameOrigin(allowed.origin)
    }

    private func reportVisibility() {
        let isVisible = isVisible && occlusionState.contains(.visible)
        guard isVisible != isReportedVisible else { return }
        isReportedVisible = isVisible
        onVisibilityChange(isVisible)
    }

    private func reportFront() {
        let isInFront = isKeyWindow && focus.isActive
        guard isInFront != isReportedInFront else { return }
        isReportedInFront = isInFront
        onFrontChange(isInFront)
    }
}

enum PanelPlacement {
    static func origin(for size: CGSize, in area: CGRect) -> CGPoint {
        let top = max(0, area.height - size.height) * 0.36
        return CGPoint(x: (area.midX - size.width / 2).rounded(), y: (area.maxY - top - size.height).rounded())
    }

    /// The frame, moved the least so that it is whole inside the area that it covers most. `nil` without areas.
    static func clamped(_ frame: CGRect, to areas: [CGRect]) -> CGRect? {
        func overlap(_ area: CGRect) -> CGFloat {
            let common = area.intersection(frame)
            return common.isNull ? -hypot(area.midX - frame.midX, area.midY - frame.midY) : common.width * common.height
        }
        guard let area = areas.max(by: { overlap($0) < overlap($1) }) else { return nil }
        var frame = frame
        frame.origin.x = max(area.minX, min(frame.minX, area.maxX - frame.width))
        // If it does not fit, the top is what has to be visible.
        frame.origin.y = min(area.maxY - frame.height, max(frame.minY, area.minY))
        return frame
    }
}

extension NSView {
    var firstTextView: NSTextView? {
        if let view = self as? NSTextView { return view }
        for view in subviews { if let found = view.firstTextView { return found } }
        return nil
    }
}

