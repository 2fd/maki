import DBCore
import DBMemcached
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct ReadOnlyTests {
    /// Every command of protocol.txt that changes something, and the ones whose effect is not known to be harmless (RO-5).
    @Test(arguments: [
        "gat 60 a", "gats 60 a", "set a 0 0 \"1\"", "add a 0 0 \"1\"", "replace a 0 0 \"1\"", "append a 0 0 \"1\"", "prepend a 0 0 \"1\"",
        "cas a 0 0 1 \"1\"", "delete a", "incr a 1", "decr a 1", "touch a 0", "flush_all", "flush_all 10", "verbosity 1",
        "stats reset", "stats detail on", "stats detail off", "stats detail", "stats detail dump x", "stats sizes_enable", "stats sizes_disable",
        "stats RESET", "stats settings x", "stats whatever", "ms a \"1\"", "md a", "ma a", "me a x",
        "mg a v T30", "mg a N30", "mg a R30 v", "mg a E5", "mg a v t f c k T0", "mg a z", "mg a q0 v", "mg a t30 T", "mg a v1",
    ]) func refusesWithoutSending(command: String) async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1")
        for purpose in [SessionPurpose.agent(readOnly: true), .interactive(readOnly: true)] {
            let session = try await MemcachedSession.open(fake.server.endpoint, purpose: purpose)
            let error = await failure { try await session.run(command) }
            // The parser refuses the quiet flag for every session.
            #expect(error?.kind == (command.contains(" q") ? "syntax" : "unsupported"))
            await session.close()
        }
        #expect(fake.commands == [])
        #expect(fake.item("a")?.value == Data("1".utf8))
    }

    @Test(arguments: [
        "get a b", "gets a", "version", "stats", "stats settings", "stats items", "stats slabs", "stats sizes", "stats conns", "stats detail dump",
        "stats cachedump 1 100", "lru_crawler metadump all", "mg a", "mg a v t f c k s h l u Ox C5", "mg YQ== b v",
        "mn", "me a", "stats extstore",
    ]) func allowsReading(command: String) async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint, purpose: .agent(readOnly: true))
        _ = try await session.run(command)
    }

    @Test func runsOneCommandAtATime() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint, purpose: .agent(readOnly: true))
        #expect(await failure { try await session.execute("get a\nget b", options: ExecuteOptions()) }?.kind == "unsupported")
        #expect(fake.commands == [])
    }

    @Test func refusesEveryMutation() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint, purpose: .interactive(readOnly: true))
        let key = Data("a".utf8)
        for mutation in [KeyMutation.setString(key: key, value: key), .setTTL(key: key, ttl: nil), .delete(keys: [key]), .rename(key: key, to: key)] {
            #expect(await failure { try await session.mutate(mutation) } == .unsupported("This session is read-only."))
        }
        #expect(fake.commands == [])
        #expect(try await session.readKey(key, limit: 1)?.content.rows == [[.text("1")]])
        #expect(try await session.scanKeys(pattern: nil, cursor: nil, limit: 10).keys.count == 1)
    }
}
