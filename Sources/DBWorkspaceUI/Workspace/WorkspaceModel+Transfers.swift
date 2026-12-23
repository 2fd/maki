import DBCore
import Foundation

/// Dumps and restores of the database of the window (DMP-1, DMP-7).
extension WorkspaceModel {
    /// Asks what to dump, or says why it cannot be done.
    /// - Parameter objects: chosen at first. Empty for the whole database.
    func askForDump(of objects: [ObjectRef] = []) {
        guard canPerform(.dump), let database = databaseToTransfer() else { return }
        transfers.prepareDump(of: objects, database: database)
    }

    /// Asks for a file, or says why it cannot be done.
    func askForRestore() {
        guard canPerform(.restore), databaseToTransfer() != nil else { return }
        guard connection.safeMode != .readOnly else {
            return failure = Failure("This connection is read-only", detail: "Its safe mode is Read-only, and a restore writes data. Change it in the connection settings to restore a dump.")
        }
        transfers.prepareRestore { [weak self] in self?.databaseToTransfer() }
    }

    /// The one that the window shows. Without it, the user learns why.
    private func databaseToTransfer() -> String? {
        let engine = connection.engine
        guard !DumpFormat.supported(by: engine).isEmpty else {
            failure = Failure("\(engine.displayName) has no dumps", detail: "Its servers do not promise to list all their keys, so a copy could miss some and nobody would know.")
            return nil
        }
        if let database = databaseInUse, !database.isEmpty { return database }
        failure = catalog.databases.isEmpty ? Failure("There is no connection yet", detail: "This connection does not say which database it uses. Connect first, and try again.")
            : Failure("Choose a database first", detail: "A dump has the content of one database, and this window is in none.")
        return nil
    }

    /// Call it after `close`. Returns when the dumps and restores that it stopped are in the history. A server may take long to stop, so limit
    /// the wait.
    public func finishTransfers() async {
        await transfers.finish()
        await context.finishRecording()
    }

    /// Shows a file in the Finder, unless it was moved or deleted.
    func showInFinder(_ url: URL) {
        guard (try? url.checkResourceIsReachable()) == true else {
            return failure = Failure("The file is not there any more", detail: "“\(url.lastPathComponent.revealed(to: 100))” was moved, renamed or deleted.")
        }
        transfers.services?.reveal(url)
    }

    /// Reads everything again that a restore may have changed. Returns how many open tables have changes that are not saved: those stay
    /// as they are.
    func restored(into database: String, of connection: ConnectionConfig) -> Int {
        guard self.connection.isSameServer(as: connection), database == databaseInUse else { return 0 }
        context.reload()
        let concerned = tabs.filter { ($0.model.belongsToDatabase || $0.key != nil) && $0.model.canPerform(.refresh) }
        let kept = concerned.filter { $0.model.unsavedChangeCount > 0 || $0.model.isShowingSheet }
        for tab in concerned where !kept.contains(where: { $0 === tab }) { tab.model.perform(.refresh) }
        return kept.count
    }

    private var databaseInUse: String? { link.database ?? connection.database ?? (connection.engine == .redis ? "0" : nil) }
}

extension Transfers {
    /// What closing the window does to the ones that run.
    var interruptions: [String] {
        let dumps = running.count { !$0.isRestore }
        return [
            dumps == 0 ? nil : dumps == 1 ? "A dump is still running and will be stopped. Its file will be deleted." : "\(dumps.formatted()) dumps are still running and will be stopped. Their files will be deleted.",
            running.first(where: \.isRestore).map { restore in
                let engine = restore.connection.engine
                let outcome = !restore.mayLeaveChanges ? "\(engine.displayName) undoes what it did." : engine == .postgres ? "What it already did may stay in the database." : "\(engine.displayName) cannot undo what it already did."
                return "A restore is still running and will be stopped. \(outcome)"
            },
        ].compactMap(\.self)
    }
}
