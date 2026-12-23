import AppKit

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let perform: @MainActor () -> Void

    init(_ title: String, symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = .command, perform: @escaping @MainActor () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        keyEquivalentModifierMask = modifiers
        target = self
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @MainActor @objc private func run() { perform() }

    @MainActor static func make(_ item: GridMenuItem) -> NSMenuItem {
        if item.isSeparator { return .separator() }
        let menuItem = ClosureMenuItem(item.title, symbol: item.symbol, perform: item.action)
        if !item.children.isEmpty {
            let submenu = NSMenu(title: item.title)
            submenu.autoenablesItems = false
            for child in item.children { submenu.addItem(make(child)) }
            menuItem.submenu = submenu
        }
        return menuItem
    }
}
