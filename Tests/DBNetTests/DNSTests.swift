import DBCore
import Foundation
import Testing
@testable import DBNet

private func name(_ labels: String...) -> [UInt8] { labels.flatMap { [UInt8($0.utf8.count)] + $0.utf8 } + [0] }

@Suite struct DNSTests {
    @Test func readsSRVRecords() {
        let data = Data([0, 10, 0, 5, 0x69, 0x89] + name("shard-00", "abc_1", "mongodb", "net"))
        #expect(DNSRecordData.srv(data) == SRVRecord(priority: 10, weight: 5, port: 27017, target: "shard-00.abc_1.mongodb.net"))
        #expect(DNSRecordData.srv(Data([0, 0, 0, 0, 0, 0, 0]))?.target == "")
        // A slice does not start at index 0.
        #expect(DNSRecordData.srv((Data([9, 9]) + data).dropFirst(2))?.port == 27017)
    }

    @Test(arguments: [
        [], [0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 1, 5, 0x61], [0, 0, 0, 0, 0, 1, 1, 0x61], [0, 0, 0, 0, 0, 1, 0, 0],
        [0, 0, 0, 0, 0, 1, 0xC0, 0x0C], [0, 0, 0, 0, 0, 1, 64] + [UInt8](repeating: 0x61, count: 64) + [0],
        [0, 0, 0, 0, 0, 1] + name("a.b"), [0, 0, 0, 0, 0, 1] + name("a\u{0}b"), [0, 0, 0, 0, 0, 1] + name("a/b"),
        [0, 0, 0, 0, 0, 1] + (0..<130).flatMap { _ in [1, 0x61] } + [0],
    ] as [[UInt8]])
    func rejectsMalformedSRVRecords(bytes: [UInt8]) {
        #expect(DNSRecordData.srv(Data(bytes)) == nil)
    }

    @Test func readsTXTRecords() {
        #expect(DNSRecordData.txt(Data([10] + "authSource".utf8 + [6] + "=admin".utf8)) == "authSource=admin")
        #expect(DNSRecordData.txt(Data()) == "")
        #expect(DNSRecordData.txt(Data([0])) == "")
        #expect(DNSRecordData.txt(Data([5, 0x61])) == nil)
        #expect(DNSRecordData.txt(Data([1, 0xFF])) == nil)
    }

    @Test(arguments: ["", "a\u{0}b", String(repeating: "a", count: 2000)]) func rejectsInvalidNames(name: String) async {
        await #expect(throws: DBError.self) { try await DNSResolver.srv(name) }
    }

    /// The outcome depends on the network, but there must be one, and in time.
    @Test(.timeLimit(.minutes(1))) func alwaysFinishes() async {
        let start = ContinuousClock.now
        do {
            #expect(try await DNSResolver.txt("does-not-exist.invalid", timeout: .milliseconds(500)).isEmpty)
        } catch {
            #expect(error is DBError)
        }
        #expect(start.duration(to: .now) < .seconds(5))
    }

    @Test func canBeCancelled() async {
        let query = Task { try await DNSResolver.srv("_none._tcp.does-not-exist.invalid", timeout: .seconds(30)) }
        query.cancel()
        let start = ContinuousClock.now
        _ = await query.result
        #expect(start.duration(to: .now) < .seconds(5))
    }
}
