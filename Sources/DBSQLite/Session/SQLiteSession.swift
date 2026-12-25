import DBCore
import DBLanguage
import Foundation
import SQLite3
import Synchronization

/// A session with a SQLite file. Each one has a thread of its own, where every call to SQLite of the session happens, one after another.
actor SQLiteSession: DatabaseSession {
    nonisolated let engine = Engine.sqlite
    nonisolated let purpose: SessionPurpose
    nonisolated let tuning: Tuning
    /// Without a mark, it is any file that is in the place of this one.
    nonisolated let file: SQLiteFile
    /// Nothing can write in the file here: by the purpose of the session, by the settings of the connection, or by both.
    nonisolated let isReadOnly: Bool

    private nonisolated let thread = SQLiteThread()
    nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }
    nonisolated let interruption = Interruption()
    private nonisolated let isClosed = Atomic(false)
    /// What others ask while the thread works.
    private nonisolated let face = Mutex(Face())
    private struct Face {
        var isOpen = false
        /// See `leavingWhenStuck`.
        var isLost = false
        var guarantee = ReadOnlyGuarantee.unchecked
    }

    /// `nil` before it opens and after it closes.
    private var handle: SQLiteHandle? {
        didSet {
            let guarantee = guarantee, isOpen = handle != nil
            face.withLock { ($0.isOpen, $0.guarantee) = (isOpen, guarantee) }
        }
    }
    private var identity: DatabaseFile.Identity?
    /// The version of the schema when somebody read the rows of a table that only their numbers tell apart.
    var rowNumbers: [String: String] = [:]
    private var isSnapshotOpen = false
    /// A copy or a restore is running.
    var isCopying = false
    private var memoryLimit: Int64 { isCopying ? SQLiteLibrary.memoryOfCopies : purpose.isInteractive ? tuning.memory : tuning.agentMemory }
    /// What the user should know about the file, shown with the next result.
    private var pendingNotices: [String] = []

    struct Tuning: Sendable {
        /// How long it waits for another app that uses the file (LITE-3).
        var patience = Duration.seconds(5)
        /// How long SQLite has to stop, once it was told to.
        var grace = Duration.seconds(5)
        /// Bytes of one result in memory. An agent gets much less than this.
        var resultBytes = 512 << 20
        var agentResultBytes = 64 << 20
        /// Bytes that SQLite can have in memory while it works: a few of the longest values.
        var memory: Int64 = 3 << 29
        var agentMemory: Int64 = 256 << 20
        /// Bytes of temporary files, for an agent that only reads. One that writes can put as much as it wants in the database anyway, and makes indexes of
        /// large tables.
        var agentTemporaryBytes: Int64 = 1 << 30
        /// A table that takes longer than this is not counted (DAT-2).
        var countLimit = Duration.seconds(3)
        /// Where the private copies of a dump and of a restore go.
        var temporaryFolder = FileManager.default.temporaryDirectory
    }

    static func open(_ file: SQLiteFile, purpose: SessionPurpose, connectTimeout: Duration, tuning: Tuning = Tuning()) async throws -> SQLiteSession {
        let session = SQLiteSession(file, purpose: purpose, tuning: tuning)
        try await session.leavingWhenStuck { try await session.start(patience: connectTimeout) }
        return session
    }

    private init(_ file: SQLiteFile, purpose: SessionPurpose, tuning: Tuning) {
        self.file = file
        self.purpose = purpose
        self.tuning = tuning
        isReadOnly = purpose.isReadOnly || file.isReadOnly || file.isImmutable
    }

    // MARK: State

    nonisolated var serverInfo: ServerInfo { SQLiteLibrary.info }
    nonisolated var currentDatabase: String? { nil }
    nonisolated var isAlive: Bool { !isClosed.load(ordering: .acquiring) && face.withLock { $0.isOpen && !$0.isLost } }
    nonisolated var isLost: Bool {
        get { face.withLock { $0.isLost } }
        set { face.withLock { $0.isLost = newValue } }
    }

    nonisolated var readOnlyGuarantee: ReadOnlyGuarantee { face.withLock { $0.guarantee } }
    private var guarantee: ReadOnlyGuarantee {
        guard isReadOnly, let handle, handle.isFileReadOnly, handle.isDefensive else { return .unchecked }
        return .server(reason: "SQLite has the file open only to read, and refuses every statement that does more than that.")
    }

    /// The file has no users: what counts is whether this one can write in it.
    nonisolated func userAccess() async throws -> UserAccess? {
        file.isReadOnly || file.isImmutable || Darwin.access(file.path, W_OK) != 0 ? .readOnly : .readWrite
    }

    nonisolated func ping() async throws { try await leavingWhenStuck { try await self.perform { try $0.checkFile() } } }
    nonisolated func cancel() async { interruption.cancel() }

    nonisolated func close() async {
        isClosed.store(true, ordering: .releasing)
        interruption.cancel()
        // Also when nobody waits for it any more.
        let release = Task { await release() }
        _ = try? await leavingWhenStuck { await release.value }
    }

    func release() { handle = nil }

    /// Also after a cancellation. A transaction of the user is not a snapshot, and stays.
    func closeSnapshot() {
        guard isSnapshotOpen else { return }
        isSnapshotOpen = false
        handle?.rollBack()
    }

    /// One moment of the database for several calls, until `closeSnapshot`.
    func openSnapshot(_ handle: SQLiteHandle) throws {
        try handle.run("BEGIN")
        isSnapshotOpen = true
        do {
            try handle.checkFile()
            try handle.connectVirtualTables()
        } catch {
            closeSnapshot()
            throw error
        }
    }

    // MARK: Opening

    private func start(patience: Duration) async throws {
        interruption.patience = patience
        defer { interruption.patience = tuning.patience }
        try await perform(on: { try self.openFile() }) { _ in }
    }

    @discardableResult
    private func openFile() throws -> SQLiteHandle {
        guard SQLiteLibrary.isThreadSafe else { throw DBError.unsupported("The SQLite of this Mac cannot be used from more than one thread.") }
        // The last one, if any, before the new one: two of them would be two readers of the same file.
        handle = nil
        let found = try findFile()
        let hadIndex = DatabaseFile.hasContent(found.logIndex)
        let new = try SQLiteHandle(path: found.path, role: .session(isReadOnly: isReadOnly, isAgent: !purpose.isInteractive), isImmutable: file.isImmutable,
                                   interruption: interruption)
        if isReadOnly, !new.isFileReadOnly { throw DBError.unsupported("SQLite does not confirm that the file is open only to read, so nothing can run.") }
        if !purpose.isInteractive, isReadOnly { new.temporaryFiles.limit(to: tuning.agentTemporaryBytes) }
        guard new.isOpen(found) else { throw DBError.connection("Another file took the place of the database while it was being opened. Try again.") }
        // Without it, a statement could change the schema by hand (LITE-2).
        if !new.isDefensive, !purpose.isInteractive { throw DBError.unsupported("This version of SQLite has no defensive mode, so agents cannot use its files.") }
        do {
            try new.checkFile()
        } catch {
            guard isReadOnly, !file.isImmutable, new.header()?.usesLog == true, found.makeEmptyLog() else { throw error }
            try new.checkFile()
        }
        // Again, now that SQLite has the files next to it open.
        if !purpose.isInteractive { try found.checkIsTheOnlyOne() }

        pendingNotices = found.notices(isWritable: !isReadOnly, isImmutable: file.isImmutable)
        try new.limitCache()
        if !isReadOnly, new.isFileReadOnly { pendingNotices.append("The file can only be read: its permissions do not let this user write in it.") }
        if isReadOnly, !hadIndex, DatabaseFile.hasContent(found.logIndex) {
            pendingNotices.append("The database uses a log (WAL). To read it, SQLite needs the files “-wal” and “-shm” next to it, so they were made and stay there. They are empty.")
        }
        (handle, identity, rowNumbers) = (new, found.identity, [:])
        return new
    }

    /// The file, as it is now. For the sessions that act on what somebody approved, also the ones of the copies and the restores of a person, it is refused when
    /// it can be another one.
    func findFile() throws -> DatabaseFile {
        let found = try DatabaseFile(file.path)
        if !purpose.isInteractive { try found.checkIsTheOnlyOne() }
        guard file.mark == nil || file.mark == found.mark else { throw DBError.file("Another file took the place of the database since this was approved. Nothing was read or changed.") }
        return found
    }

    /// Another file can take the place of this one: a migration that starts over, a `git checkout`. SQLite would go on with the old one, which nobody
    /// else sees any more, and what is written there would be lost.
    private func currentHandle() throws -> SQLiteHandle {
        guard !isClosed.load(ordering: .acquiring) else { throw DBError.connection("The session is closed.") }
        // Whoever waited for its turn was told that nothing ran.
        guard !isLost else { throw Self.lost }
        // It could not open the new file the last time.
        guard let handle else { return try openFile() }
        guard try findFile().identity != identity else { return handle }
        guard purpose.isInteractive else { throw DBError.connection("Another file took the place of the database while it was open.") }
        let hadTransaction = handle.isInTransaction
        let new = try openFile()
        if hadTransaction { throw DBError.connection("Another file took the place of the database, so the open transaction was lost. The new file is open now.") }
        pendingNotices.append("Another file took the place of the database, so it was opened again.")
        return new
    }

    func takeNotices() -> [String] {
        defer { pendingNotices = [] }
        return pendingNotices
    }

    // MARK: Calls

    /// Runs `body` as one call, that `cancel` and the cancellation of the task can stop.
    func perform<Value>(_ body: (SQLiteHandle) throws -> Value) async throws -> Value { try await perform(on: { try self.currentHandle() }, body) }

    private func perform<Value>(on open: () throws -> SQLiteHandle, _ body: (SQLiteHandle) throws -> Value) async throws -> Value {
        let call = interruption.makeCall()
        return try await withTaskCancellationHandler {
            // In this order, a cancellation is never lost.
            interruption.begin(call)
            Turn.current?.start()
            defer { interruption.end() }
            guard !Task.isCancelled else { throw DBError.cancelled }
            guard SQLiteLibrary.limitMemory(to: memoryLimit) || purpose.isInteractive else {
                throw DBError.unsupported("The SQLite of this Mac does not let the app limit its memory, so agents cannot use its files.")
            }
            return try body(try open())
        } onCancel: { [interruption] in
            interruption.cancel(call)
        }
    }

    /// Runs `body` with the database as it is at one moment, and lets it do nothing but read. It leaves no lock behind: a reader can block the app
    /// that writes in the file (LITE-3).
    ///
    /// The order matters. `BEGIN` alone takes no snapshot, and a virtual table writes in its own tables, as far as SQLite can tell, when it is used for
    /// the first time.
    func reading<Value>(_ handle: SQLiteHandle, _ body: () throws -> Value) throws -> Value {
        // The transaction of the user stays as it is.
        let isOwn = !handle.isInTransaction
        if isOwn { try handle.run("BEGIN") }
        defer {
            handle.guardian.mode = .app
            if isOwn { handle.rollBack() }
        }
        if !isSnapshotOpen {
            try handle.checkFile()
            try handle.connectVirtualTables()
        }
        handle.guardian.mode = .readOnly
        return try body()
    }
}

extension SessionPurpose {
    var isInteractive: Bool { if case .interactive = self { true } else { false } }
}
