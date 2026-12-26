/// Exit codes (CLI-4). The skill has more about what an agent has to do about each one.
struct ExitCodeEntry {
    var code: Int32
    var meaning: String
    /// What to do next, for who only has the help.
    var advice: String?

    static let all = [
        ExitCodeEntry(code: 0, meaning: "Done"),
        ExitCodeEntry(code: 1, meaning: "Failed", advice: "The message says why. Correct the statement, and after two tries show the error to the user"),
        ExitCodeEntry(code: 2, meaning: "Wrong usage", advice: "Nothing ran, and nobody was asked. Correct the command"),
        ExitCodeEntry(code: 3, meaning: "Denied or expired", advice: "Stop. Tell the user what you wanted to run and why, and wait"),
        ExitCodeEntry(code: 4, meaning: "Blocked by policy", advice: "Nobody was asked. The reasons say why: ask for less, or show the statement to the user"),
        ExitCodeEntry(code: 5, meaning: "App not available", advice: "Tell the user what the message says"),
        ExitCodeEntry(code: 6, meaning: "Timeout", advice: "It was stopped. Ask for less, or use a longer --timeout. After a change, first check with a read what it did"),
        ExitCodeEntry(code: 7, meaning: "Unknown outcome", advice: "It may have run, all of it or a part. Check with a read before you repeat it"),
    ]
}
