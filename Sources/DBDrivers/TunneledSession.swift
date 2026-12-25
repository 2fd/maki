import DBCore
import DBNet
import Foundation

/// A session that reaches its server through an SSH tunnel. It keeps the tunnel open while it lives and, when `ssh` ends,
/// opens both again (ENG-4).
///
/// Most drivers only know a local port, and must not reconnect by themselves then: it is closed, or belongs to another process that would
/// get the password. Everything else is up to the driver.
actor TunneledSession<Session: DatabaseSession>: DatabaseSession {
    struct Link: Sendable {
        let session: Session
        /// The one that was reached. A driver that goes on to another of its servers opens another tunnel in `passage`.
        let server: HostPort
        let passage: TunnelPassage
        /// `nil` once the session closed.
        var tunnel: SSHTunnel? { passage.openedTunnel(to: server) }
    }
    typealias Dial = @Sendable () async throws -> Link

    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose

    private let dial: Dial
    private var link: Link
    private var redial: SharedWork<Link>?
    private var isClosed = false
    /// `ssh` runs, but nothing gets through.
    private var isTunnelStuck = false
    /// The user may have left a transaction open. The driver knows better, but it goes away with its tunnel.
    private var mayHoldTransaction = false
    private var mayHaveLostTransaction = false
    /// Shown with the next result.
    private var pendingNotices: [String] = []

    init(_ link: Link, dial: @escaping Dial) {
        engine = link.session.engine
        purpose = link.session.purpose
        self.link = link
        self.dial = dial
    }

    // MARK: Tunnel

    private var isTunnelOpen: Bool { !isTunnelStuck && link.tunnel?.isOpen == true }

    private static var closed: DBError { .connection("The session is closed.") }
    private static var dropped: DBError { TunnelPassage.dropped }

    /// The current link, or a new one if the tunnel is gone. Nothing was sent yet, so nothing runs twice.
    private func ready() async throws -> Link {
        while true {
            guard !isClosed else { throw Self.closed }
            if isTunnelOpen { return link }
            guard case .interactive = purpose else { throw Self.dropped }
            let work: SharedWork<Link>
            if let redial, redial.canBeJoined { work = redial } else {
                work = startRedial()
                redial = work
            }
            // Only the first of the calls that waited replaces the link.
            guard let fresh = try await work.value(), redial === work else { continue }
            redial = nil
            await replaceLink(with: fresh)
        }
    }

    private func startRedial() -> SharedWork<Link> {
        SharedWork { [dial, previous = link.session] in
            let fresh = try await dial()
            do {
                // Not through the configuration, where MongoDB takes the database as the one that has the user.
                if let database = await previous.currentDatabase, await fresh.session.currentDatabase != database {
                    try await fresh.session.useDatabase(database)
                }
            } catch {
                await fresh.session.close()
                throw error
            }
            return fresh
        }
    }

    private func replaceLink(with fresh: Link) async {
        guard !isClosed else { return await fresh.session.close() }
        let previous = link.session
        link = fresh
        isTunnelStuck = false
        mayHaveLostTransaction = mayHaveLostTransaction || mayHoldTransaction
        mayHoldTransaction = false
        pendingNotices = ["The SSH tunnel had dropped and was opened again."
            + (engine.isSQL ? " Session settings and temporary tables were lost." : "")]
        // A call that still waits for its turn there must not make the driver connect to the old port.
        Task { await previous.close() }
    }

    /// Runs one call of the driver, with errors that name the server instead of the local end of the tunnel.
    private func run<Value: Sendable>(on link: Link, _ body: @Sendable (Session) async throws -> Value) async throws -> Value {
        do {
            return try await body(link.session)
        } catch let error as DBError {
            switch error {
            case .connection, .timeout:
                // ssh needs up to 45 seconds to notice that the network is gone, for example after the Mac slept.
                if await !link.session.isAlive, !isClosed, link.passage === self.link.passage {
                    isTunnelStuck = true
                    link.passage.forget()
                }
            default: break
            }
            throw link.passage.naming(error)
        }
    }

    private func run<Value: Sendable>(_ body: @Sendable (Session) async throws -> Value) async throws -> Value {
        try await run(on: try await ready(), body)
    }

    private func withNotices(_ result: ResultSet) -> ResultSet {
        var result = result
        result.notices = pendingNotices + result.notices
        pendingNotices = []
        return result
    }

    // MARK: Session

    var serverInfo: ServerInfo { get async { await link.session.serverInfo } }
    var readOnlyGuarantee: ReadOnlyGuarantee { get async { await link.session.readOnlyGuarantee } }
    var chargesForReading: Bool { get async { await link.session.chargesForReading } }
    func userAccess() async throws -> UserAccess? { try await run { try await $0.userAccess() } }
    var currentDatabase: String? { get async { await link.session.currentDatabase } }
    var isAlive: Bool {
        get async {
            guard !isClosed, isTunnelOpen else { return false }
            return await link.session.isAlive
        }
    }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let link = try await ready()
        // Outside its transaction, the statement could not be undone.
        if mayHaveLostTransaction {
            mayHaveLostTransaction = false
            throw DBError.connection("The SSH tunnel dropped, and the server rolled back any open transaction. "
                + "The session is connected again: check your work and run the statement again.")
        }
        mayHoldTransaction = mayHoldTransaction || TransactionWords.appear(in: text, of: engine)
        var results = try await run(on: link) { try await $0.execute(text, options: options) }
        if let first = results.first { results[0] = withNotices(first) }
        return results
    }

    func cancel() async {
        redial?.cancel()
        await link.session.cancel()
    }

    /// Fails when the tunnel dropped: it does not open another one.
    func ping() async throws {
        guard !isClosed else { throw Self.closed }
        guard isTunnelOpen else { throw Self.dropped }
        try await run(on: link) { try await $0.ping() }
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        redial?.cancel()
        await link.session.close()
        link.passage.close()
    }

    func listDatabases() async throws -> [String] { try await run { try await $0.listDatabases() } }
    func useDatabase(_ name: String) async throws { try await run { try await $0.useDatabase(name) } }
    func listSchemas() async throws -> [String] { try await run { try await $0.listSchemas() } }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { try await run { try await $0.listObjects(schema: schema) } }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await run { try await $0.describe(object) } }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { withNotices(try await run { try await $0.browse(request) }) }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { try await run { try await $0.count(object, filter: filter) } }
    func preview(_ changes: ChangeSet) async throws -> [String] { try await run { try await $0.preview(changes) } }
    func apply(_ changes: ChangeSet) async throws { try await run { try await $0.apply(changes) } }
}

extension TunneledSession: KeyValueSession where Session: KeyValueSession {
    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        try await run { try await $0.scanKeys(pattern: pattern, cursor: cursor, limit: limit) }
    }
    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? { try await run { try await $0.readKey(key, limit: limit) } }
    func mutate(_ mutation: KeyMutation) async throws { try await run { try await $0.mutate(mutation) } }
}

/// A dump and a restore are the work of one connection: another one would not see the same snapshot, nor be in the same transaction. So
/// they never open the tunnel again, not even before they start, and they end with it.
extension TunneledSession: DumpingSession where Session: DumpingSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await runWithoutRedialing { try await $0.dump(request, to: output, progress: progress) }
    }

    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await runWithoutRedialing { try await $0.restore(inspection, from: input, options: options, progress: progress) }
    }

    private func runWithoutRedialing(_ body: @Sendable (Session) async throws -> DumpReport) async throws -> DumpReport {
        guard !isClosed else { throw Self.closed }
        guard isTunnelOpen, let tunnel = link.tunnel else { throw Self.dropped }
        // Before a restore sends anything, its driver reads the whole file. If the tunnel drops meanwhile, a driver that connects again by
        // itself would go to a port that is not of the tunnel any more. A closed session does not connect.
        let watch = Task { [session = link.session] in
            while tunnel.isOpen { try await Task.sleep(for: .milliseconds(100)) }
            // Whatever was using the connection notices too, and its error says more than the one of a closed session.
            try await Task.sleep(for: .milliseconds(500))
            await session.close()
        }
        defer { watch.cancel() }
        do {
            return try await run(on: link, body)
        } catch {
            guard let error = error is CancellationError ? .cancelled : error as? DBError else { throw error }
            throw await explain(error, tunnel)
        }
    }

    /// How far a restore got is in the error of the driver, so nothing takes its place.
    private func explain(_ error: DBError, _ tunnel: SSHTunnel) async -> DBError {
        guard !Task.isCancelled else { return error }
        switch error {
        case .cancelled: return await hasEnded(tunnel) ? Self.dropped : error
        case .connection, .outcomeUnknown, .timeout: return await hasEnded(tunnel) ? error.adding("The SSH tunnel dropped.") : error
        default: return error
        }
    }

    /// The connections of `ssh` close a moment before the system says that it ended.
    private func hasEnded(_ tunnel: SSHTunnel) async -> Bool {
        for _ in 0..<20 where tunnel.isOpen { try? await Task.sleep(for: .milliseconds(10)) }
        return !tunnel.isOpen
    }
}

/// Finds statements that may leave a transaction open. A wrong guess only costs one more click after a tunnel drops, so any
/// appearance of these words counts, even in a string.
enum TransactionWords {
    static func appear(in text: String, of engine: Engine) -> Bool {
        let names: [String] = switch engine {
        case .postgres: ["begin", "start"]
        // A procedure may start one, and AND CHAIN and `completion_type` start one after another.
        case .mysql: ["begin", "start", "autocommit", "chain", "completion_type", "call", "execute", "lock", "xa"]
        case .redis: ["multi", "watch"]
        case .memcached, .mongodb: []
        // No tunnel goes to these.
        case .sqlite, .bigquery: []
        }
        let words = Set(names.map { Array($0.utf8) })
        guard let longest = words.map(\.count).max() else { return false }
        // Bytes and not characters: the text may be a dump of many megabytes.
        var word: [UInt8] = []
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): if word.count <= longest { word.append(byte | 0x20) }
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), 0x80...:
                if word.count <= longest { word.append(byte) }
            default:
                if words.contains(word) { return true }
                word.removeAll(keepingCapacity: true)
            }
        }
        return words.contains(word)
    }
}
