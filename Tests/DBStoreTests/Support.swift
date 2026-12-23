import DBCore
import DBStore
import Foundation
import SQLite3
import Synchronization
import Testing

/// A folder that disappears with the value.
final class TemporaryFolder: Sendable {
    let url: URL
    init() {
        url = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory).appending(path: "dbstore-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
    var database: URL { url.appending(path: "nested/history.sqlite") }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// Runs SQL with a handle of its own, as another process would. Returns the first column of the first row.
    @discardableResult
    func sql(_ text: String) throws -> String? {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open(database.path(percentEncoded: false), &handle) == SQLITE_OK)
        var statement: OpaquePointer?
        var result: String?
        for part in text.split(separator: ";") {
            try #require(sqlite3_prepare_v2(handle, String(part), -1, &statement, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(handle)))")
            let status = sqlite3_step(statement)
            result = status == SQLITE_ROW ? sqlite3_column_text(statement, 0).map { String(cString: $0) } : nil
            sqlite3_finalize(statement)
            try #require(status == SQLITE_ROW || status == SQLITE_DONE)
        }
        return result
    }

    /// A connection in the middle of a transaction that reads.
    struct Reader {
        fileprivate let handle: OpaquePointer?
        func close() { sqlite3_close(handle) }
    }

    func reader() throws -> Reader {
        var handle: OpaquePointer?
        try #require(sqlite3_open(database.path(percentEncoded: false), &handle) == SQLITE_OK)
        try #require(sqlite3_exec(handle, "BEGIN; SELECT count(*) FROM saved_queries", nil, nil, nil) == SQLITE_OK)
        return Reader(handle: handle)
    }

    /// Everything SQLite wrote, including the write-ahead log.
    func allBytes() throws -> Data {
        try FileManager.default.contentsOfDirectory(at: database.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .reduce(into: Data()) { $0 += try Data(contentsOf: $1) }
    }

    func permissions(_ path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.appending(path: path).path(percentEncoded: false))[.posixPermissions] as? Int
    }
}

/// A backend whose failures the test decides.
final class ScriptedVaultBackend: VaultBackend {
    struct State {
        var data: Data?
        var loadError: (any Error)?
        var saveError: (any Error)?
        var saves = 0
        var loads = 0
    }
    let state = Mutex(State())

    func load() throws -> Data? {
        try state.withLock { state in
            state.loads += 1
            if let error = state.loadError { throw error }
            return state.data
        }
    }
    func save(_ data: Data) throws {
        try state.withLock { state in
            if let error = state.saveError { throw error }
            state.data = data
            state.saves += 1
        }
    }
    var data: Data? { state.withLock { $0.data } }
    var saves: Int { state.withLock { $0.saves } }
    var loads: Int { state.withLock { $0.loads } }
    func set(data: Data?) { state.withLock { $0.data = data } }
    func failLoading(with error: (any Error & Sendable)?) { state.withLock { $0.loadError = error } }
    func failSaving(with error: (any Error & Sendable)?) { state.withLock { $0.saveError = error } }
}

func makeConnection(_ name: String = "Shop", alias: String = "", access: AgentAccess = .readOnly, group: String? = nil) -> ConnectionConfig {
    ConnectionConfig(name: name, engine: .postgres, hosts: [HostPort(host: "db.example.com", port: 5432)], username: "ada", password: "hunter2",
                     database: "shop", group: group, alias: alias, agentAccess: access)
}
