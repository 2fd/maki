import AppKit
import QuartzCore

/// Hides the windows, sheets and panels of the app behind the lock window, and brings them back (LOCK-3, LOCK-7).
///
/// The windows stay open: their drafts, tabs and unsaved changes are not touched.
@MainActor
final class WindowCurtain: LockCurtain {
    private struct HiddenWindow {
        weak var window: NSWindow?
        let wasMiniaturized: Bool
        let alpha: CGFloat
        let ignoredMouse: Bool
    }

    private var hidden: [HiddenWindow] = []
    private weak var keyWindow: NSWindow?
    private var panel: PromptPanel?
    private var observers: [any NSObjectProtocol] = []
    private let focus = FocusKeeper.shared
    private let windows: @MainActor () -> [NSWindow]

    /// - Parameter windows: replaceable in tests.
    init(windows: @escaping @MainActor () -> [NSWindow] = { NSApplication.shared.windows }) { self.windows = windows }

    func lower(for lock: AppLock, isFloating: Bool) {
        if panel == nil {
            keyWindow = NSApplication.shared.keyWindow.flatMap { $0 is PromptPanel ? nil : $0 }
            observe()
        }
        let panel = panel ?? makePanel(for: lock)
        self.panel = panel
        hideWindows()
        if isFloating {
            if !panel.isFloating { focus.remember() }
            panel.isFloating = true
            if !panel.isKeyWindow { panel.present() }
        } else {
            let wasFloating = panel.isFloating
            panel.isFloating = false
            if focus.isActive {
                if !panel.isVisible { panel.present() } else if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
            } else if wasFloating || !panel.isVisible {
                panel.center()
                panel.orderBack(nil)
            }
            if wasFloating { focus.restore() }
        }
        // The Mac may sleep as soon as this returns.
        CATransaction.flush()
    }

    func raise() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        panel?.close()
        panel = nil
        for entry in hidden.reversed() { show(entry) }
        hidden = []
        if focus.isActive { keyWindow?.makeKeyAndOrderFront(nil) }
        focus.restore()
    }

    // MARK: -

    private func makePanel(for lock: AppLock) -> PromptPanel {
        let panel = PromptPanel(title: "Locked", content: LockView(lock), focus: focus, onCancel: { [weak lock] in lock?.cancelUnlocking() },
                                onVisibilityChange: { [weak lock] in lock?.windowVisibilityChanged($0) }, onFrontChange: { [weak lock] in lock?.windowFrontChanged($0) })
        panel.isFloating = false
        panel.stayUnderDialogs { [weak lock] in lock?.flow?.hasDialog == true }
        return panel
    }

    /// From the front to the back.
    private func hideWindows() {
        let visible = windows().filter { isContent($0) && ($0.isVisible || $0.isMiniaturized) && $0.alphaValue > 0 }
        for window in visible.sorted(by: { $0.orderedIndex < $1.orderedIndex }) { hide(window) }
    }

    /// Menus and the items of the menu bar live in windows too, over the level of any window with data.
    private func isContent(_ window: NSWindow) -> Bool { window !== panel && window.level.rawValue < NSWindow.Level.mainMenu.rawValue }

    private func hide(_ window: NSWindow) {
        let entry = HiddenWindow(window: window, wasMiniaturized: window.isMiniaturized, alpha: window.alphaValue, ignoredMouse: window.ignoresMouseEvents)
        // A question for an agent is denied by the lock, so its panel must not come back.
        if !(window is PromptPanel) { hidden.append(entry) }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        NSApplication.shared.removeWindowsItem(window)
        // A full screen window that is ordered out leaves its space behind, and a sheet belongs to its window.
        if !window.styleMask.contains(.fullScreen), window.sheetParent == nil { window.orderOut(nil) }
    }

    private func show(_ entry: HiddenWindow) {
        guard let window = entry.window else { return }
        window.alphaValue = entry.alpha
        window.ignoresMouseEvents = entry.ignoredMouse
        if !window.isExcludedFromWindowsMenu { NSApplication.shared.addWindowsItem(window, title: window.title, filename: false) }
        if entry.wasMiniaturized { window.miniaturize(nil) } else if !window.isVisible { window.orderFront(nil) }
    }

    /// Anything that opens while the app is locked is hidden too.
    private func observe() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hideWindows() }
            })
        }
    }
}
