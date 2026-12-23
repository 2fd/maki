import AppKit

extension NSView {
    /// Takes the keyboard focus once the window has finished adding its views.
    func focusSoon() {
        Task { @MainActor [weak self] in if let self, let window { window.makeFirstResponder(self) } }
    }
}
