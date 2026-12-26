import DBCore
import DBLanguage

/// The parser only accepts known commands and returns them typed. `MemcachedCommand.isReadOnly` decides which ones read (RO-5); this
/// says what the others do.
enum MemcachedPolicy {
    static func assess(_ text: String) -> (findings: Findings, count: Int) {
        var findings = Findings()
        do {
            let commands = try MemcachedCommandParser.parse(text)
            for command in commands { check(command, &findings) }
            return (findings, commands.count)
        } catch {
            findings.refuseUnreadable(error)
            return (findings, StatementSplitter.split(text, language: .memcached).count)
        }
    }

    private static func check(_ command: MemcachedCommand, _ findings: inout Findings) {
        guard !command.isReadOnly else { return }
        switch command {
        case .get, .version, .metadump: findings.refuseEffect("This command is not known to be read-only.", kind: .unknown)
        case .getAndTouch: findings.refuseEffect("gat changes the expiration of the keys it reads.", kind: .write)
        case .store: findings.refuseEffect("Writes a value.", kind: .write, action: .update)
        case .delete: findings.refuseEffect("Deletes a key.", kind: .write)
        case .increment, .decrement: findings.refuseEffect("Changes a counter.", kind: .write, action: .update)
        // An expiration in the past deletes the key.
        case .touch: findings.refuseEffect("Changes the expiration of a key.", kind: .write)
        case .flushAll: findings.refuseEffect("Deletes every key.", kind: .write, isDestructive: true)
        case .verbosity: findings.refuseEffect("Changes the log level of the server.", kind: .administration)
        case .stats: findings.refuseEffect("This use of stats can change the server.", kind: .administration)
        case .meta(let meta): check(meta, &findings)
        }
    }

    private static func check(_ meta: MemcachedMeta, _ findings: inout Findings) {
        switch meta.verb {
        case .get, .debug, .noop: findings.refuseEffect("Some of these flags can change the item, or are not known.", kind: .write)
        case .set: findings.refuseEffect("Writes a value.", kind: .write, action: .update)
        case .delete: findings.refuseEffect("Deletes a key or marks it as stale.", kind: .write)
        case .arithmetic: findings.refuseEffect("Changes a counter.", kind: .write, action: .update)
        }
    }
}
