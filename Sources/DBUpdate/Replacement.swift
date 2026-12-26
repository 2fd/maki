import Darwin
import Foundation

/// Puts a prepared update in the place of the installed app (UPD-7). The app has to have ended.
public struct Replacement: Sendable {
    let installed: URL
    let update: PreparedUpdate
    let rules: AppRules
    var swap: @Sendable (URL, URL) throws(UpdateError) -> Void = Self.exchange

    init(installed: URL, update: PreparedUpdate, rules: AppRules) { (self.installed, self.update, self.rules) = (installed, update, rules) }

    public init(installed: URL, update: PreparedUpdate, team: Team, current: ReleaseVersion) {
        // It may be minutes since it was checked, and the user may be without network now. What Apple says about it was asked then.
        self.init(installed: installed, update: update, rules: AppRules(team: team, current: current).withoutNetwork)
    }

    /// At every moment there is a whole app in its place. The old one is only deleted when the new one opened.
    /// - Parameter open: opens the app. If it throws, the old one comes back.
    public func perform(open: () throws -> Void) throws(UpdateError) {
        do {
            // Again, because it waited in a folder where other programs of the user can write.
            try rules.check(update.app, is: update.version)
            try swap(installed, update.app)
        } catch {
            update.discard()
            throw error
        }
        do {
            // Now nothing can change it between the check and its use.
            try rules.check(installed, is: update.version)
            try open()
        } catch {
            do { try swap(installed, update.app) } catch { throw .notRestored(path: update.app.path(percentEncoded: false)) }
            update.discard()
            throw .wrap(error)
        }
        // Since the exchange, this is the old one.
        update.discard()
    }

    /// Both change places in one step, or nothing happens.
    static func exchange(_ one: URL, _ other: URL) throws(UpdateError) {
        guard renamex_np(one.path(percentEncoded: false), other.path(percentEncoded: false), UInt32(RENAME_SWAP)) == 0 else {
            throw .notReplaced("\(String(cString: strerror(errno))).")
        }
    }
}
