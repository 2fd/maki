import DBLanguage

/// Why a read-only session refuses a command (RO-5). What it refuses is decided by `isReadOnly`, which the policy uses too.
enum ReadOnlyRules {
    /// `nil` when the command only reads.
    static func violation(_ command: MemcachedCommand) -> String? {
        guard !command.isReadOnly else { return nil }
        return switch command {
        case .stats: "This “stats” subcommand is not allowed in a read-only session."
        case .meta(let meta) where meta.verb == .get: "“mg” has a flag that is not allowed in a read-only session."
        default: "This command is not allowed in a read-only session."
        }
    }
}
