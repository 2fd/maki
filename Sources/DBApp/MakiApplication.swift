import AppKit

/// Sends Edit > Paste to the connections window when the clipboard has a connection string (CON-1). A text field with the focus
/// would otherwise take it, and show the password.
final class MakiApplication: NSApplication {
    /// The last word on where a paste goes. `nil` until the app is ready.
    var pasteRouter: PasteRouter?

    override func sendAction(_ action: Selector, to target: Any?, from sender: Any?) -> Bool {
        if action == #selector(NSText.paste(_:)), pasteRouter?.route() == true { return true }
        return super.sendAction(action, to: target, from: sender)
    }

    /// Only reached when nothing in the window takes the paste. It keeps the menu item enabled while there is something to route.
    @objc func paste(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(paste(_:)) ? pasteRouter?.canRoute == true : super.validateUserInterfaceItem(item)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(paste(_:)) ? pasteRouter?.canRoute == true : super.validateMenuItem(menuItem)
    }
}
