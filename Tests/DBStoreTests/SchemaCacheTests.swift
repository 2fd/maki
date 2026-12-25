import DBCore
@testable import DBStore
import Foundation
import Testing

@Suite struct SchemaCacheTests {
    private let folder = TemporaryFolder()
    private let backend = ScriptedVaultBackend()
    private let shop = makeConnection("Shop"), blog = makeConnection("Blog")
    private let snapshot = SchemaSnapshot(database: "shop", databases: ["analytics", "shop"], schemas: ["audit", "public"], schema: "audit",
                                          objects: [ObjectInfo(ref: ObjectRef(schema: "audit", name: "secret_table"), estimatedRows: 7, sizeBytes: 8, comment: "Note")])

    /// As another run of the app.
    private func cache(_ backend: ScriptedVaultBackend? = nil) -> SchemaCache { SchemaCache(vault: ConnectionVault(backend: backend ?? self.backend), folder: folder.url) }
    private func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false))) ?? []).sorted() }
    private func file(_ connection: ConnectionConfig) -> URL { folder.url.appending(path: connection.id.uuidString) }

    @Test func theNextRunReadsWhatThisOneSaved() async throws {
        #expect(await cache().snapshot(of: shop) == nil)
        await cache().save(snapshot, of: shop)
        #expect(await cache().snapshot(of: shop) == snapshot)
        #expect(await cache().snapshot(of: blog) == nil)
        // One key, written once.
        #expect(backend.saves == 1)
    }

    @Test func theDiskHasNothingToRead() async throws {
        await cache().save(snapshot, of: shop)
        #expect(files() == [shop.id.uuidString])
        let bytes = try Data(contentsOf: file(shop))
        for text in ["secret_table", "audit", "shop", "db.example.com", "ada"] { #expect(bytes.range(of: Data(text.utf8)) == nil) }
        #expect(try folder.permissions(shop.id.uuidString) == 0o600 && folder.permissions("") == 0o700)
    }

    @Test func anotherKeyDeletesEverything() async throws {
        await cache().save(snapshot, of: shop)
        await cache().save(snapshot, of: blog)
        let other = ScriptedVaultBackend()
        try await ConnectionVault(backend: other).setSetting(Data(repeating: 1, count: 32), for: SchemaCache.settingKey)
        #expect(await cache(other).snapshot(of: shop) == nil)
        #expect(files().isEmpty)
    }

    @Test func aLostKeyDeletesEverything() async throws {
        await cache().save(snapshot, of: shop)
        let empty = cache(ScriptedVaultBackend())
        #expect(await empty.snapshot(of: blog) == nil)
        #expect(files().isEmpty)
        await empty.save(snapshot, of: blog)
        #expect(await empty.snapshot(of: blog) == snapshot)
    }

    @Test func aFileThatWasChangedOrMovedDeletesEverything() async throws {
        await cache().save(snapshot, of: shop)
        try FileManager.default.copyItem(at: file(shop), to: file(blog))
        #expect(await cache().snapshot(of: blog) == nil)
        #expect(files().isEmpty)
        await cache().save(snapshot, of: shop)
        try Data("short".utf8).write(to: file(shop))
        #expect(await cache().snapshot(of: shop) == nil)
        #expect(files().isEmpty)
    }

    /// The key may be there: only macOS did not give it.
    @Test func aVaultThatCannotBeReadDeletesNothingAndIsNotAskedAgain() async throws {
        await cache().save(snapshot, of: shop)
        backend.failLoading(with: VaultError.accessDenied)
        let locked = cache(), loads = backend.loads
        #expect(await locked.snapshot(of: shop) == nil)
        await locked.save(snapshot, of: blog)
        #expect(files() == [shop.id.uuidString] && backend.loads == loads + 1)
        backend.failLoading(with: nil)
        #expect(await cache().snapshot(of: shop) == snapshot)
    }

    @Test func aKeyThatCannotBeKeptIsNotUsed() async throws {
        backend.failSaving(with: VaultError.accessDenied)
        await cache().save(snapshot, of: shop)
        #expect(files().isEmpty)
    }

    @Test func anotherPlaceOrUserStartsWithoutIt() async throws {
        await cache().save(snapshot, of: shop)
        var same = shop
        (same.name, same.password, same.color, same.safeMode) = ("Store", "changed", .red, .readOnly)
        #expect(await cache().snapshot(of: same) == snapshot)
        var moved = shop, other = shop
        moved.hosts[0].host = "other.example.com"
        other.username = "bob"
        #expect(await cache().snapshot(of: moved) == nil)
        #expect(await cache().snapshot(of: other) == nil)
        #expect(files() == [shop.id.uuidString])
    }

    @Test func aDeletedConnectionLeavesNothing() async throws {
        let cache = cache()
        await cache.save(snapshot, of: shop)
        await cache.save(snapshot, of: blog)
        await cache.delete(connectionID: shop.id)
        // Its window was still saving.
        await cache.save(snapshot, of: shop)
        #expect(files() == [blog.id.uuidString])
    }
}
