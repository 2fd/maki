import AppKit
import DBApprovalUI
import DBCore
import SwiftUI

/// A window of the app. The panels for approvals and for the lock belong to `DBApprovalUI`.
enum WindowID: Hashable {
    case connections, activity, settings, updates
    case workspace(ConnectionConfig.ID)
}

/// Opens the windows of the app, or brings them to the front. While the app is locked they wait: LOCK-3 allows only one window.
@MainActor
final class Windows {
    private struct Entry {
        weak var window: NSWindow?
        /// Also true for a window in the Dock or behind the lock. SwiftUI can keep a closed window and show it again.
        var isOpen = true
        let observer: any NSObjectProtocol
    }

    static let connectionsScene = "connections", activityScene = "activity", workspaceScene = "workspace", updatesScene = "updates"

    /// The window is closing for good, however that happened. Hiding it for the lock does not count.
    var onClose: (WindowID) -> Void = { _ in }

    private let lock: AppLock
    private var open: ((WindowID) -> Void)?
    private(set) var waiting: [WindowID] = []
    private var entries: [WindowID: Entry] = [:]

    init(lock: AppLock) { self.lock = lock }

    /// Before this, windows wait.
    func connect(_ open: @escaping (WindowID) -> Void) { self.open = open }

    func show(_ id: WindowID) {
        waiting.removeAll { $0 == id }
        waiting.append(id)
        openWaiting()
    }

    /// Call it when the app is unlocked.
    func openWaiting() {
        guard !lock.isContentHidden, let open else { return }
        let ids = waiting
        waiting = []
        for id in ids {
            entries[id]?.isOpen = true
            if let window = entries[id]?.window, window.isMiniaturized { window.deminiaturize(nil) }
            open(id)
        }
    }

    /// Closes it without asking anything.
    func close(_ id: WindowID) {
        waiting.removeAll { $0 == id }
        guard let entry = entries[id], entry.isOpen, let window = entry.window else { return }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
    }

    var hasOpen: Bool { entries.values.contains { $0.isOpen && $0.window != nil } }

    func window(_ id: WindowID) -> NSWindow? { entries[id]?.window }

    func attach(_ window: NSWindow, as id: WindowID) {
        guard entries[id]?.window !== window else { return }
        if let old = entries[id] { NotificationCenter.default.removeObserver(old.observer) }
        // macOS would write the titles to disk, and they are names of connections (D7).
        window.isRestorable = false
        window.tabbingMode = .disallowed
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self, weak window] _ in
            MainActor.assumeIsolated { if let window { self?.closed(window, id) } }
        }
        entries[id] = Entry(window: window, observer: observer)
    }

    private func closed(_ window: NSWindow, _ id: WindowID) {
        guard entries[id]?.window === window else { return }
        entries[id]?.isOpen = false
        onClose(id)
    }
}

extension Windows {
    /// SwiftUI only gives these actions to its own views and menus.
    func connect(_ openWindow: OpenWindowAction, _ openSettings: OpenSettingsAction) {
        connect { id in
            switch id {
            case .connections: openWindow(id: Self.connectionsScene)
            case .activity: openWindow(id: Self.activityScene)
            case .updates: openWindow(id: Self.updatesScene)
            case .workspace(let connection): openWindow(id: Self.workspaceScene, value: connection)
            case .settings: openSettings()
            }
        }
    }
}

extension View {
    /// Tells `windows` which window this view is in.
    func window(_ id: WindowID, in windows: Windows) -> some View { background { WindowFinder(id: id, windows: windows) } }
}

private struct WindowFinder: NSViewRepresentable {
    let id: WindowID
    let windows: Windows

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {
        view.found = { [windows, id] in windows.attach($0, as: id) }
        if let window = view.window { windows.attach(window, as: id) }
    }

    final class Finder: NSView {
        var found: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found?(window) }
        }
    }
}
