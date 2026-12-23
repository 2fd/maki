/// Whether the content of the app can be seen (LOCK-8). Anything but `unlocked` hides it, also what is not known yet.
struct LockMachine: Sendable, Equatable {
    enum State: Sendable, Equatable {
        /// The setting was not read yet.
        case unknown
        case unreadable(String)
        case unlocked
        case locked
    }

    enum Event: Sendable, Equatable {
        case settingRead(isEnabled: Bool)
        case settingUnreadable(String)
        /// "Lock now", or the Mac goes to sleep or wakes up (LOCK-2).
        case lockRequested
        case authenticated
        case settingChanged(isEnabled: Bool)
    }

    private(set) var state = State.unknown
    private(set) var isEnabled = false

    var isLocked: Bool { state != .unlocked }

    mutating func handle(_ event: Event) {
        switch (state, event) {
        case (.unknown, .settingRead(let isEnabled)), (.unreadable, .settingRead(let isEnabled)):
            self.isEnabled = isEnabled
            state = isEnabled ? .locked : .unlocked
        case (.unknown, .settingUnreadable(let problem)), (.unreadable, .settingUnreadable(let problem)):
            state = .unreadable(problem)
        case (.unlocked, .lockRequested):
            if isEnabled { state = .locked }
        case (.locked, .authenticated):
            state = .unlocked
        case (.unlocked, .settingChanged(let isEnabled)), (.locked, .settingChanged(let isEnabled)):
            self.isEnabled = isEnabled
        default: break
        }
    }
}
