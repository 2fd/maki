import Foundation

/// Flags of the commands of a server, from `COMMAND INFO`.
struct ServerCommandFlags: Sendable, Hashable {
    /// By lowercase name; subcommands as `object|encoding`.
    private var flags: [String: Set<String>] = [:]

    /// Each entry is `[name, arity, flags, …]`, with the subcommands in the tenth place since Redis 7. Commands that the
    /// server lacks are null. Entries of another shape are left out.
    init(_ reply: RESPValue) {
        for entry in reply.elements ?? [] { add(entry) }
    }

    private mutating func add(_ entry: RESPValue) {
        guard let fields = entry.elements, fields.count >= 3, let name = fields[0].text, let words = fields[2].elements else { return }
        flags[name.lowercased()] = Set(words.compactMap { $0.text?.lowercased() })
        guard fields.count >= 10, let subcommands = fields[9].elements else { return }
        for case .list(let subcommand) in subcommands where subcommand.count < 10 || subcommand[9].elements?.isEmpty ?? true {
            add(.list(subcommand))
        }
    }

    /// `nil` when the server did not describe the command.
    func flags(of name: String, subcommand: String?) -> Set<String>? {
        let name = name.lowercased()
        return subcommand.flatMap { flags["\(name)|\($0.lowercased())"] } ?? flags[name]
    }
}
