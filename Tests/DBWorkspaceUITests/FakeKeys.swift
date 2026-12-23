import DBCore
import DBDesign
import Foundation
@testable import DBWorkspaceUI

struct FakeKey: Sendable {
    var type = KeyType.string
    var rows: [ResultRow]
    var ttl: Duration?
    var attributes: [String: String] = [:]

    static func text(_ value: String, ttl: Duration? = nil, attributes: [String: String] = ["encoding": "embstr"]) -> FakeKey { FakeKey(rows: [[.text(value)]], ttl: ttl, attributes: attributes) }
    static func hash(_ fields: [(String, String)], ttl: Duration? = nil) -> FakeKey {
        FakeKey(type: .hash, rows: fields.map { [.text($0), .text($1)] }, ttl: ttl, attributes: ["encoding": "listpack"])
    }

    var columns: [ResultColumn] {
        let names = switch type {
        case .string, .other: ["value"]
        case .hash: ["field", "value"]
        case .list: ["index", "value"]
        case .set: ["member"]
        case .sortedSet: ["member", "score"]
        case .stream: ["id", "fields"]
        }
        return names.map { ResultColumn(name: $0, typeName: $0 == "index" ? "integer" : $0 == "score" ? "number" : $0 == "fields" ? "json" : "string", kind: $0 == "index" ? .integer : $0 == "score" ? .decimal : $0 == "fields" ? .json : .text) }
    }

    func info(_ key: Data) -> KeyInfo {
        KeyInfo(name: String(validating: key, as: UTF8.self) ?? key.map { "\\x" + String($0, radix: 16) }.joined(), rawKey: key, type: type, ttl: ttl,
                sizeBytes: rows.joined().reduce(56) { $0 + ($1.keyBytes?.count ?? 8) })
    }
}

struct FakeScan: Sendable, Equatable {
    let pattern: String?, cursor: String?, limit: Int
}

extension FakeServer {
    /// A server with these keys in its first database.
    static func keys(_ keys: [String: FakeKey], allowsListing: Bool = true) -> FakeServer {
        let server = FakeServer([])
        server.state.withLock {
            $0.keys = ["0": Dictionary(uniqueKeysWithValues: keys.map { (Data($0.utf8), $1) })]
            $0.allowsListing = allowsListing
        }
        return server
    }

    /// The keys of a small shop, with every type.
    static func shopKeys() -> FakeServer {
        var keys: [String: FakeKey] = [
            "config:maintenance": .text("off"), "counter:orders": .text("10420", attributes: ["encoding": "int"]), "motd": .text(""),
            "feature:flags": .hash([("new-checkout", "1"), ("dark-mode", "1"), ("gift-cards", "0")]),
            "queue:emails": FakeKey(type: .list, rows: (0..<640).map { [.int(Int64($0)), .text(#"{"id":\#($0),"template":"order-shipped"}"#)] }, attributes: ["encoding": "quicklist"]),
            "online:users": FakeKey(type: .set, rows: (1...35).map { [.text("user:\($0 * 4)")] }, attributes: ["encoding": "hashtable"]),
            "leaderboard:weekly": FakeKey(type: .sortedSet, rows: (1...80).map { [.text("user:\($0)"), .decimal("\(990 - $0 * 7).5")] }, attributes: ["encoding": "skiplist"]),
            "events:orders": FakeKey(type: .stream, rows: (0..<40).map { [.text("17664000\(10 + $0)000-0"), .json(#"{"order":"\#(10_300 + $0)","type":"paid"}"#)] }, attributes: ["encoding": "stream"]),
        ]
        for id in 1...12 {
            keys["user:\(id):profile"] = .hash([("name", "Ana Pérez"), ("email", "user\(id)@example.com"), ("plan", "plus"), ("logins", "\(id * 7)"), ("settings", #"{"theme":"dark","tags":["a","b"]}"#)])
            if id % 2 == 0 { keys["user:\(id):cart"] = FakeKey(type: .list, rows: [[.int(0), .text("product:4")]], ttl: .seconds(604_800)) }
        }
        for id in 1...30 { keys["session:\(String(id * 7_919_333, radix: 16))"] = .text(#"{"user_id":\#(id),"csrf":"example-\#(id)","created_at":"2026-03-04 10:24:00"}"#, ttl: .seconds(id * 437), attributes: ["encoding": "raw"]) }
        return .keys(keys)
    }

    var scans: [FakeScan] { state.withLock(\.scans) }
    var mutations: [KeyMutation] { state.withLock(\.mutations) }
    func key(_ name: String, in database: String = "0") -> FakeKey? { state.withLock { $0.keys[database]?[Data(name.utf8)] } }
    func setKey(_ name: String, _ key: FakeKey?, in database: String = "0") { state.withLock { $0.keys[database, default: [:]][Data(name.utf8)] = key } }
}

actor FakeKeySession: KeyValueSession {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    private let server: FakeServer
    private var database: String
    private(set) var isAlive = true

    init(server: FakeServer, engine: Engine, purpose: SessionPurpose, database: String) {
        self.server = server
        self.engine = engine
        self.purpose = purpose
        self.database = database
    }

    private var keys: [Data: FakeKey] { server.state.withLock { $0.keys[database] ?? [:] } }

    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        server.state.withLock { $0.scans.append(FakeScan(pattern: pattern, cursor: cursor, limit: limit)) }
        try await server.enter(.scanKeys)
        guard server.state.withLock(\.allowsListing) else { throw DBError.unsupported("This server does not allow listing keys. Search for an exact key instead.") }
        let names = keys.keys.sorted { $0.lexicographicallyPrecedes($1) }
        let start = cursor.flatMap { Int($0) } ?? 0
        let page = names[min(start, names.count)...].prefix(limit)
        // As the server does: the filter comes after the page, so a page can be empty.
        let found = page.filter { key in pattern.map { fnmatch($0, String(decoding: key, as: UTF8.self), 0) == 0 } ?? true }
        return KeyPage(keys: found.compactMap { key in keys[key]?.info(key) }, nextCursor: start + page.count < names.count ? String(start + page.count) : nil)
    }

    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? {
        try await server.enter(.readKey)
        guard !key.contains(0x20) || engine == .redis else { throw DBError.unsupported("A Memcached key has no spaces.") }
        guard let found = keys[key] else { return nil }
        let isCut = found.rows.count > limit
        return KeyDetail(info: found.info(key), content: ResultSet(columns: found.columns, rows: Array(found.rows.prefix(limit)), isTruncated: isCut),
                         totalCount: isCut ? found.rows.count : nil, attributes: found.attributes)
    }

    func mutate(_ mutation: KeyMutation) async throws {
        try await server.enter(.mutate)
        guard !Task.isCancelled else { throw DBError.cancelled }
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        try server.state.withLock { state in
            var keys = state.keys[database] ?? [:]
            func existing(_ key: Data) throws -> FakeKey { if let found = keys[key] { found } else { throw DBError.conflict("The key no longer exists.") } }
            switch mutation {
            case .setString(let key, let value): keys[key] = FakeKey(rows: [[String(validating: value, as: UTF8.self).map(DBValue.text) ?? .bytes(value)]], ttl: keys[key]?.ttl, attributes: keys[key]?.attributes ?? [:])
            case .setHashField(let key, let field, let value):
                var hash = keys[key] ?? .hash([])
                let row: ResultRow = [.text(String(decoding: field, as: UTF8.self)), .text(String(decoding: value, as: UTF8.self))]
                if let index = hash.rows.firstIndex(where: { $0[0] == row[0] }) { hash.rows[index] = row } else { hash.rows.append(row) }
                keys[key] = hash
            case .deleteHashField(let key, let field):
                var hash = try existing(key)
                hash.rows.removeAll { $0[0].keyBytes == field }
                keys[key] = hash.rows.isEmpty ? nil : hash
            case .setTTL(let key, let ttl):
                var found = try existing(key)
                found.ttl = ttl
                keys[key] = found
            case .rename(let key, let name):
                let found = try existing(key)
                guard keys[name] == nil else { throw DBError.conflict("Another key already has that name.") }
                (keys[key], keys[name]) = (nil, found)
            case .delete(let removed): for key in removed { keys[key] = nil }
            }
            state.keys[database] = keys
            state.mutations.append(mutation)
        }
    }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        server.state.withLock { $0.executed.append(Executed(text: text, limit: options.rowLimit, database: database)) }
        try await server.enter(.execute)
        if let known = server.state.withLock({ $0.answers[text] }) { return known }
        let words = text.split(separator: " ").map { Data($0.utf8) }
        if words.first == Data("HGET".utf8), words.count == 3 {
            return [ResultSet(columns: [ResultColumn(name: "value")], rows: [[keys[words[1]]?.rows.first { $0[0].keyBytes == words[2] }?[1] ?? .null]])]
        }
        if text == "DBSIZE" { return [ResultSet(columns: [ResultColumn(name: "value")], rows: [[.int(Int64(keys.count))]])] }
        return [ResultSet(commandTag: "OK")]
    }

    var serverInfo: ServerInfo { ServerInfo(product: engine.displayName, version: engine == .redis ? "8.0.2" : "1.6.39") }
    var currentDatabase: String? { engine == .redis ? database : nil }
    func cancel() {}
    func ping() {}
    func close() { isAlive = false }
    func listDatabases() async throws -> [String] { engine == .redis ? (0..<16).map(String.init) : [] }
    func useDatabase(_ name: String) async throws { database = name }
    func listSchemas() async throws -> [String] { [] }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw noTables }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw noTables }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw noTables }
    func preview(_ changes: ChangeSet) async throws -> [String] { throw noTables }
    func apply(_ changes: ChangeSet) async throws { throw noTables }
    private var noTables: DBError { .unsupported("There are no tables.") }
}

extension Fixture {
    /// The keys on screen.
    var keys: KeyBrowserModel { workspace.context.keys }

    /// The workspace of a server with keys, with the first ones loaded.
    static func keys(_ server: FakeServer = .shopKeys(), engine: Engine = .redis, safeMode: SafeMode = .off, environment: ConnectionEnvironment = .local, rowsPerPage: Int = 500) async throws -> Fixture {
        let fixture = try Fixture(server, engine: engine, safeMode: safeMode, environment: environment, rowsPerPage: rowsPerPage, database: engine == .redis ? "0" : nil)
        fixture.workspace.start()
        try await until { !fixture.keys.isLoading && (fixture.keys.tree != nil || fixture.keys.failure != nil) && !fixture.workspace.catalog.objects.isLoading }
        return fixture
    }

    /// Opens a key and waits for its value.
    @discardableResult
    func openKey(_ name: String) async throws -> KeyTabModel {
        workspace.openKey(name)
        guard let key = workspace.selectedTab?.key else { throw Failure("There is no key on screen.") }
        try await until { !key.isLoading }
        return key
    }

    func search(_ text: String) async throws {
        keys.text = text
        keys.runSearch()
        try await until { !self.keys.isLoading }
    }

    /// The question on screen.
    func question() throws -> KeyChange {
        guard let change = workspace.context.keyChange else { throw Failure("There is no question on screen.") }
        return change
    }

    /// Accepts it and waits for the server.
    func submit(_ change: KeyChange) async throws {
        change.submit()
        try await until { change.phase != .saving || self.workspace.context.keyChange !== change }
    }
}
