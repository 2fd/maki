import DBCore
import DBRedis
import Foundation
import Testing

/// The example of `docs/redis-dump.md`. Its values were written with `base64` and its checksum with `shasum`, not with this code.
private let documented = """
    {"format":"redisdump","version":1,"product":"Redis","serverVersion":"7.0.0","database":0,"clusterNode":false,"createdAt":"2026-01-02T03:04:05Z"}
    {"key":"bXlrZXk=","type":"string","expiresAt":null,"size":13,"value":"AMAKCgBun1dFDq5juw=="}
    {"key":"/wA=","type":"string","expiresAt":1767326645000,"size":13,"value":"AMAKCgBun1dFDq5juw=="}
    {"end":true,"keys":2,"leftOut":0,"sha256":"71ecd172da372118d7bf59602bbf666cd399e7f19e2e538e53822c5cf9237f53"}

    """

@Suite("Redis: dump files", .timeLimit(.minutes(1)))
struct DumpFileTests {
    private func inspect(_ file: DumpFile) async throws -> DumpInspection { try await RedisDumpFile.inspect(DumpReader(file.descriptor)) }

    @Test func `Reads the example of the documentation`() async throws {
        // dev.sh gives paths from the root of the repository, and SwiftPM whole ones.
        let page = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../docs/redis-dump.md")
        #expect(try String(contentsOf: page, encoding: .utf8).contains("```\n" + documented + "```\n"))
        let inspection = try await inspect(DumpFile(documented))
        #expect(inspection == DumpInspection(format: .redisKeys, engine: .redis, source: "Redis 7.0.0", database: "0", items: 2,
                                             warnings: ["1 key of the dump already expired. A restore leaves out expired keys."]))
        #expect(!inspection.isDestructive)
    }

    @Test func `Recognizes its files by their start`() {
        #expect(RedisDumpFile.recognizes(bytes(documented).prefix(RedisDumpFile.signatureLength)))
        #expect(RedisDumpFile.recognizes(bytes(documented.replacingOccurrences(of: #""version":1"#, with: #""version":9"#))))
        for other in ["", "PGDMP", "{\"format\":\"redisdump\"", "-- MySQL dump", "REDIS0011", "{\"a\":1}"] {
            #expect(!RedisDumpFile.recognizes(bytes(other)), "\(other)")
        }
    }

    /// Wherever a copy stops, what there is of the file is not a dump.
    @Test func `A file cut at any byte is refused`() async throws {
        let whole = bytes(documented)
        for length in 0..<whole.count {
            let error = await failure { try await inspect(DumpFile(whole.prefix(length))) }
            #expect(error?.isFile == true, "\(length) bytes")
        }
    }

    @Test func `A file with any byte changed is refused`() async throws {
        let whole = bytes(documented)
        for index in whole.indices {
            for change in [0x01, 0x20] as [UInt8] {
                var changed = whole
                changed[index] ^= change
                #expect(await failure { try await inspect(DumpFile(changed)) }?.isFile == true, "byte \(index)")
            }
        }
    }

    @Test func `Something after the end is refused`() async throws {
        for extra in ["\n", " ", documented] {
            #expect(await failure { try await inspect(DumpFile(documented + extra)) } == .file("The dump is damaged: there is something after its end."))
        }
    }

    /// The checksum of these files is right: someone made them on purpose.
    @Test(arguments: [
        "", "{}", "[]", "null", #"{"key":"YQ==","type":"string","expiresAt":null,"size":3,"value":"YWJj"} "#, #"{ "key":"YQ==","type":"string","expiresAt":null,"size":3,"value":"YWJj"}"#,
        #"{"key":"YQ=","type":"string","expiresAt":null,"size":3,"value":"YWJj"}"#, #"{"key":"Y Q=","type":"string","expiresAt":null,"size":3,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"str\u0041ing","expiresAt":null,"size":3,"value":"YWJj"}"#, #"{"key":"YQ==","type":"é","expiresAt":null,"size":3,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":"1","size":3,"value":"YWJj"}"#, #"{"key":"YQ==","type":"string","expiresAt":1.5,"size":3,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":99999999999999999999,"size":3,"value":"YWJj"}"#, #"{"key":"YQ==","type":"string","expiresAt":,"size":3,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":null,"size":-1,"value":"YWJj"}"#, #"{"key":"YQ==","type":"string","expiresAt":null,"size":9223372036854775807,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":null,"size":99999999999999999999999,"value":"YWJj"}"#, #"{"key":"YQ==","type":"string","expiresAt":null,"size":2,"value":"YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":null,"size":0,"value":"YWJj"}"#, #"{"key":"YQ==","type":"string","expiresAt":null,"size":6,"value":"YWI=YWJj"}"#,
        #"{"key":"YQ==","type":"string","expiresAt":null,"size":3,"value":"YW-j"}"#, #"{"key":"YQ==","type":"string","expiresAt":null,"value":"YWJj","size":3}"#,
        #"{"key":"YQ==","type":"string","expiresAt":null,"size":3,"value":"YWJj","more":1}"#, #"{"end":true,"keys":0}"#, #"{"end":true,"#,
    ])
    func `Lines that are not as the format says are refused`(line: String) async throws {
        let error = await failure { try await inspect(.sealed([DumpFile.header, line])) }
        #expect(error == .file("The dump is damaged at line 2."))
    }

    @Test(arguments: [
        (#"{"format":"redisdump","version":2,"anything":true}"#, "This dump has version 2 of the format, and only version 1 can be read. Update \(AppIdentity.appName)."),
        (#"{"format":"redisdump","version":1}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":"1"}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":1,"product":"Red\u202eis","serverVersion":"7","database":0,"clusterNode":false}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":1,"product":"Redis","serverVersion":"7","database":-1,"clusterNode":false}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":1,"product":"\#(String(repeating: "x", count: 65))","serverVersion":"7","database":0,"clusterNode":false}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":1,"x":"\#(String(repeating: "x", count: 5000))"}"#, "The dump is damaged at line 1."),
        (#"{"format":"redisdump","version":\#(String(repeating: "[", count: 4000))}"#, "The dump is damaged at line 1."),
        (#"{"format":"pgdump","version":1}"#, "This is not a dump of Redis."),
        ("", "This is not a dump of Redis."),
    ])
    func `Headers that cannot be read say why`(header: String, message: String) async throws {
        #expect(await failure { try await inspect(.sealed([header])) } == .file(message))
    }

    @Test func `The number of keys must be the one of the final line`() async throws {
        let key = DumpFile.line(key: bytes("k"), type: "string", value: bytes("abc"))
        #expect(try await inspect(.sealed([DumpFile.header, key, key])).items == 2)
        #expect(await failure { try await inspect(.sealed([DumpFile.header, key, key], keys: 1)) }?.isFile == true)
    }

    @Test func `An empty database has a valid dump`() async throws {
        let inspection = try await inspect(.sealed([DumpFile.header]))
        #expect(inspection.items == 0)
        #expect(inspection.warnings.isEmpty)
    }

    @Test func `Tells what a user should know before a restore`() async throws {
        let header = DumpFile.header.replacingOccurrences(of: #""clusterNode":false"#, with: #""clusterNode":true"#)
            .replacingOccurrences(of: #""database":0"#, with: #""database":12"#)
        let old = (0..<3).map { DumpFile.line(key: bytes("old\($0)"), type: "string", expiresAt: 1000 * $0, value: bytes("abc")) }
        let modules = (0..<20).map { DumpFile.line(key: bytes("m\($0)"), type: "module-\(10 + $0)", value: bytes("abc")) }
        let inspection = try await inspect(.sealed([header] + old + modules, leftOut: 4))
        #expect(inspection.database == "12")
        #expect(inspection.warnings == [
            "4 keys could not be read when the dump was made, and are not in it.",
            "It has the keys of one node of a cluster, not of all of them.",
            "3 keys of the dump already expired. A restore leaves out expired keys.",
            "Some keys are of types that not every server knows: \((10..<20).map { "module-\($0)" }.joined(separator: ", ")).",
        ])
    }

    @Test func `An inspection can be cancelled`() async throws {
        let value = Data(repeating: 7, count: 3 << 20)
        let file = try DumpFile.sealed([DumpFile.header] + (0..<10).map { DumpFile.line(key: bytes("k\($0)"), type: "string", value: value) })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await inspect(file)
        }
        #expect(await failure { try await task.value } == .cancelled)
    }
}
