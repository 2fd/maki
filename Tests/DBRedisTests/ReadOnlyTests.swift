import DBCore
import DBRedis
import Foundation
import Testing

@Suite("Redis: read-only sessions", .timeLimit(.minutes(1)))
struct ReadOnlyTests {
    /// Writes, scripts, administration, and commands that nobody knows (RO-5).
    @Test(arguments: [
        "SET k v", "set k v", "RESTORE k 0 v", "DEL k", "UNLINK k", "FLUSHALL", "FLUSHDB", "EVAL \"return 1\" 0", "EVALSHA x 0", "EVAL_RO \"return 1\" 0", "FCALL f 0",
        "CONFIG SET dir /tmp", "CONFIG GET *", "GETEX k PERSIST", "GETDEL k", "GETSET k v", "SORT k STORE d", "SORT k", "GEORADIUS g 0 0 1 m STORE d",
        "BITFIELD k SET u8 0 1", "XREADGROUP GROUP g c STREAMS s >", "EXPIRE k 1", "PERSIST k", "RENAME a b", "COPY a b", "MIGRATE h 1 k 0 5",
        "SCRIPT FLUSH", "DEBUG SLEEP 1", "SHUTDOWN", "SAVE", "BGSAVE", "MULTI", "EXEC", "OBJECT FREEZE k", "MEMORY PURGE", "CLIENT KILL ID 1", "CLIENT PAUSE 1",
        "CLIENT", "SELECT 2", "ACL SETUSER x", "ACL LIST", "CLUSTER RESET", "SLOWLOG RESET", "LATENCY RESET", "MODULE LOAD x", "PUBLISH c m", "TOUCH k", "HGETEX h FIELDS 1 f",
        "SUBSCRIBE c", "MONITOR", "NOSUCHCOMMAND", "\"GET \" k", "\"\" k", "XINFO", "object", "PFADD k a", "PFMERGE a b", "SPOP s", "LPOP l", "ZPOPMIN z",
    ])
    func `Refuses what is not on the list, without sending it`(command: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect(.agent(readOnly: true))
        server.clearLog()
        let error = await failure { try await session.execute(command, options: ExecuteOptions()) }
        #expect(error?.isUnsupported == true)
        #expect(error?.message.hasSuffix("is not allowed in a read-only session.") == true)
        #expect(server.log.isEmpty)
    }

    @Test(arguments: ["GET k", "get k", "MGET k", "HGETALL h", "SCAN 0", "DUMP k", "PEXPIRETIME k", "TYPE k", "LRANGE l 0 -1", "ZRANGE z 0 -1", "OBJECT ENCODING k", "object encoding k",
                      "MEMORY USAGE k", "PING", "INFO", "ECHO hi", "STRLEN k", "XRANGE s - +"], ["7.4.0", "6.2.0", "2.6.0"])
    func `Runs reads on new and old servers`(command: String, version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        let session = try await server.connect(.interactive(readOnly: true))
        server.clearLog()
        do { _ = try await session.run(command) } catch DBError.server {}
        #expect(server.log.count == 1)
    }

    /// The second layer: whatever the list says, the server knows better.
    @Test(arguments: [["write", "fast"], ["fast"], ["readonly", "write"]])
    func `Refuses a listed command that the server does not call read-only`(flags: [String]) async throws {
        let server = try await FakeRedis(.init(flags: ["get": flags, "ping": flags, "object|encoding": flags]))
        let session = try await server.connect(.agent(readOnly: true))
        server.clearLog()
        #expect(await failure { try await session.run("GET k") }?.isUnsupported == true)
        #expect(await failure { try await session.run("OBJECT ENCODING k") }?.isUnsupported == true)
        if flags.contains("write") { #expect(await failure { try await session.run("PING") }?.isUnsupported == true) }
        #expect(server.log.isEmpty)
    }

    /// search_family.cc of Dragonfly 2: its searches are neither `readonly` nor `write`, and what changes an index is `write`.
    @Test(arguments: ["FT.SEARCH idx @name:ana", "FT.AGGREGATE idx *", "FT.INFO idx", "FT._LIST", "ft.tagvals idx tag", "FT.SYNDUMP idx"])
    func `Searches on Dragonfly run unless it calls them writes`(command: String) async throws {
        let name = String(command.lowercased().prefix { $0 != " " })
        for (flags, isAllowed) in [(["noscript", "idempotent"], true), (["readonly"], true), (["write", "idempotent"], false), (["readonly", "write"], false)] {
            let server = try await FakeRedis(.init(extraInfo: "dragonfly_version:df-v2.2.1\r\n", flags: [name: flags]))
            let session = try await server.connect(.agent(readOnly: true))
            server.on(name.uppercased(), reply: "*1\r\n:0\r\n")
            server.clearLog()
            if isAllowed {
                #expect(try await session.run(command).rows == [[.int(0)]], "\(flags)")
                #expect(server.log.count == 1)
            } else {
                #expect(await failure { try await session.run(command) }?.isUnsupported == true, "\(flags)")
                #expect(server.log.isEmpty)
            }
        }
    }

    @Test(arguments: ["FT.CREATE idx SCHEMA t TEXT", "FT.DROPINDEX idx", "FT.CONFIG SET a 1", "FT.PROFILE idx SEARCH QUERY *", "FT.NEW idx"])
    func `Search commands off the list never run, whatever the server says`(command: String) async throws {
        let name = String(command.lowercased().prefix { $0 != " " })
        let server = try await FakeRedis(.init(flags: [name: ["readonly"]]))
        let session = try await server.connect(.agent(readOnly: true))
        server.clearLog()
        #expect(await failure { try await session.run(command) }?.isUnsupported == true)
        #expect(server.log.isEmpty)
    }

    @Test func `Runs one command at a time`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect(.agent(readOnly: true))
        #expect(await failure { try await session.execute("GET a\nGET b", options: ExecuteOptions()) }?.isUnsupported == true)
    }

    @Test func `Browses keys but does not change them`() async throws {
        let server = try await FakeRedis()
        for (name, value) in [("s", .string(Data())), ("h", .hash([(bytes("f"), Data())])), ("t", .stream([]))] as [(String, Keyspace.Value)] {
            server.keyspace.put(name, value)
        }
        let session = try await server.connect(.interactive(readOnly: true))
        #expect(try await session.scanKeys(pattern: nil, cursor: nil, limit: 10).keys.count == 3)
        #expect(try await session.readKey(bytes("s"), limit: 10) != nil)
        let before = server.keyspace.databases
        server.clearLog()
        let key = bytes("s")
        for mutation in [.setString(key: key, value: key), .setHashField(key: key, field: key, value: key), .deleteHashField(key: key, field: key),
                         .setTTL(key: key, ttl: nil), .setTTL(key: key, ttl: .seconds(1)), .rename(key: key, to: bytes("x")), .delete(keys: [key])] as [KeyMutation] {
            #expect(await failure { try await session.mutate(mutation) }?.isUnsupported == true)
        }
        #expect(server.keyspace.databases == before)
        #expect(Set(server.names).isSubset(of: ["TYPE"]), "at most it looks before refusing")
    }

    @Test func `Blocking reads need a timeout here too`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect(.agent(readOnly: true))
        #expect(await failure { try await session.run("XREAD BLOCK 0 STREAMS s $") }?.isUnsupported == true)
    }
}
