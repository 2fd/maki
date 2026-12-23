/// Exit codes (CLI-4). The skill says what an agent has to do about each one.
struct ExitCodeEntry {
    var code: Int32
    var meaning: String

    static let all = [
        ExitCodeEntry(code: 0, meaning: "Done"),
        ExitCodeEntry(code: 1, meaning: "Failed"),
        ExitCodeEntry(code: 2, meaning: "Wrong usage"),
        ExitCodeEntry(code: 3, meaning: "Denied or expired"),
        ExitCodeEntry(code: 4, meaning: "Blocked by policy"),
        ExitCodeEntry(code: 5, meaning: "App not available"),
        ExitCodeEntry(code: 6, meaning: "Timeout"),
        ExitCodeEntry(code: 7, meaning: "Unknown outcome"),
    ]
}
