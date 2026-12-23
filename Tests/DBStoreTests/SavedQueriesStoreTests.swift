import DBCore
import DBStore
import Foundation
import Testing

@Suite struct SavedQueriesStoreTests {
    private let folder = TemporaryFolder()
    private let shop = UUID()

    private func names(_ store: SavedQueriesStore, engine: Engine = .postgres) async throws -> [String] {
        try await store.queries(for: shop, engine: engine).map(\.name)
    }

    @Test func offersTheQueriesOfAConnectionAndTheSharedOnesOfItsEngine() async throws {
        let store = SavedQueriesStore(url: folder.database)
        try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "query 10", text: "SELECT 10"))
        try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "Query 9", text: "SELECT 9"))
        try await store.save(SavedQuery(connectionID: nil, engine: .postgres, name: "Active locks", text: "SELECT * FROM pg_locks"))
        try await store.save(SavedQuery(connectionID: nil, engine: .mysql, name: "Processes", text: "SHOW PROCESSLIST"))
        try await store.save(SavedQuery(connectionID: UUID(), engine: .postgres, name: "Elsewhere", text: "SELECT 1"))
        #expect(try await names(store) == ["Active locks", "Query 9", "query 10"])
    }

    @Test func replacesAQueryAndUpdatesItsDate() async throws {
        let text = "ALTER USER ada PASSWORD 'kept as written';\0\n"
        var query = try await SavedQueriesStore(url: folder.database).save(SavedQuery(connectionID: shop, engine: .postgres, name: "Draft", text: text))
        let firstDate = query.updatedAt
        try await Task.sleep(for: .milliseconds(5))
        query.name = "Final"
        query.connectionID = nil
        let saved = try await SavedQueriesStore(url: folder.database).save(query)
        #expect(saved.updatedAt > firstDate)
        let stored = try await SavedQueriesStore(url: folder.database).queries(for: UUID(), engine: .postgres)
        #expect(stored == [saved])
        #expect(stored.first?.text == text)
    }

    @Test func deletesOneQueryOrThoseOfAConnection() async throws {
        let store = SavedQueriesStore(url: folder.database)
        let first = try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "A", text: ""))
        try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "B", text: ""))
        try await store.save(SavedQuery(connectionID: nil, engine: .postgres, name: "Shared", text: ""))
        try await store.delete(first.id)
        #expect(try await names(store) == ["B", "Shared"])
        try await store.deleteAll(connectionID: shop)
        #expect(try await names(store) == ["Shared"])
    }

    /// The app tells the user that the queries are deleted from this Mac.
    @Test func deletedAndReplacedTextsLeaveNoTraceInTheFiles() async throws {
        // As in the app, the history has a connection of its own to the same file.
        let history = HistoryStore(url: folder.database)
        try await history.record(HistoryEntry(connectionID: shop, connectionName: "Shop", engine: .postgres, origin: .user, statement: "SELECT 1", status: .succeeded))
        let store = SavedQueriesStore(url: folder.database)
        func isOnDisk() throws -> Bool { try folder.allBytes().contains(Data("zebra-crossing".utf8)) }

        var query = try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "A", text: "ALTER ROLE ada PASSWORD 'zebra-crossing'"))
        #expect(try isOnDisk())
        query.text = "SELECT 1"
        try await store.save(query)
        #expect(try !isOnDisk())

        query = try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "B", text: "SELECT 'zebra-crossing'"))
        try await store.delete(query.id)
        #expect(try !isOnDisk())

        try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "C", text: "SELECT 'zebra-crossing'"))
        try await store.deleteAll(connectionID: shop)
        #expect(try !isOnDisk())
        #expect(try await history.page().entries.count == 1)
    }

    /// Someone who is reading the file can prevent it, so the next use of the store tries again.
    @Test func finishesDeletingWhenNobodyReadsTheFile() async throws {
        let store = SavedQueriesStore(url: folder.database)
        let query = try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "A", text: "SELECT 'zebra-crossing'"))
        let reader = try folder.reader()
        try await store.delete(query.id)
        #expect(try await names(store) == [])
        #expect(try folder.allBytes().contains(Data("zebra-crossing".utf8)))
        reader.close()
        #expect(try await names(store) == [])
        #expect(try !folder.allBytes().contains(Data("zebra-crossing".utf8)))
    }

    @Test func skipsRowsItCannotUnderstand() async throws {
        let store = SavedQueriesStore(url: folder.database)
        try await store.save(SavedQuery(connectionID: shop, engine: .postgres, name: "Good", text: ""))
        try await store.save(SavedQuery(connectionID: shop, engine: .redis, name: "Bad", text: ""))
        try folder.sql("UPDATE saved_queries SET engine = 'oracle' WHERE name = 'Bad'")
        #expect(try await names(store) == ["Good"])
    }
}
