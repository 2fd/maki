import AppKit

/// The clipboard, replaceable in tests.
struct Clipboard {
    var read: @MainActor () -> String?
    var write: @MainActor (_ text: String, _ isSecret: Bool) -> Void

    static let system = Clipboard(
        read: { NSPasteboard.general.string(forType: .string) },
        write: { text, isSecret in
            let pasteboard = NSPasteboard.general
            // A secret does not travel to other devices through Universal Clipboard, and clipboard managers skip marked items.
            pasteboard.prepareForNewContents(with: isSecret ? .currentHostOnly : [])
            pasteboard.setString(text, forType: .string)
            if isSecret { pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
        })
}
