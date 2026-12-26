/// Decides when the connections window opens by itself: when the user comes to the app, and not when `makisql` opened it to work in the
/// background (CLI-5).
///
/// macOS sends the same event for a click in the Dock and for each `open -g` of `makisql`. The difference is that the click also brings the
/// app to the front, before the event or right after it.
struct Reception: Equatable {
    /// The vault was read, so it is known whether the app starts locked.
    var isReady = false
    /// The user has not seen a window yet, or someone opened the app again when it had none.
    private(set) var isWindowDue = true

    mutating func reopened() { isWindowDue = true }

    /// True if the window has to open now. It stays due while the app is behind others, and while an agent waits: its panel can bring the
    /// app to the front for a moment, and needs the keyboard for itself.
    mutating func opensWindow(isActive: Bool, waitingRequests: Int) -> Bool {
        guard isReady, isWindowDue, isActive, waitingRequests == 0 else { return false }
        isWindowDue = false
        return true
    }
}
