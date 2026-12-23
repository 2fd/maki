/// Names for a sentence: `“a”, “b” and “c”`, or the first ones and how many more there are.
func quotedList(_ names: [String]) -> String { shortList(names.map { "“\($0)”" }) }

/// The same for names that already have their quotes.
func shortList(_ names: [String]) -> String {
    let limit = 5
    var items = Array(names.prefix(names.count > limit + 1 ? limit : names.count))
    if names.count > items.count { items.append("\(names.count - items.count) more") }
    guard let last = items.popLast() else { return "" }
    return items.isEmpty ? last : "\(items.joined(separator: ", ")) and \(last)"
}

func counted(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }

/// What goes in the report. A file can cause a problem in each of its thousands of collections, and nobody would read them all.
struct WarningList: Sendable {
    private static let limit = 100
    private var texts: [String] = []
    private var hidden = 0

    init(_ texts: [String] = []) { self.texts = texts }

    mutating func append(_ text: String) {
        if texts.count < Self.limit { texts.append(text) } else { hidden += 1 }
    }

    var all: [String] { hidden == 0 ? texts : texts + ["There are \(hidden) more problems like these."] }
}
