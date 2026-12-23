import CryptoKit
import DBCore
import Foundation

/// The `.redisdump` format, for whoever has a file and no connection. `docs/redis-dump.md` describes it for other readers.
public enum RedisDumpFile {
    /// How many bytes of a file `recognizes` needs.
    public static let signatureLength = RedisDumpHeader.signature.utf8.count

    /// Whether a file that starts with these bytes is a dump of Redis, of any version and even if it is damaged.
    public static func recognizes(_ start: Data) -> Bool { start.starts(with: RedisDumpHeader.signature.utf8) }

    /// Reads the file from its start to its end, and throws unless it is complete and nothing in it changed since it was made.
    public static func inspect(_ input: DumpReader) async throws -> DumpInspection {
        let summary = try await check(input) { _ in }
        let (header, end) = (summary.header, summary.end)
        var warnings: [String] = []
        if end.leftOut > 0 {
            warnings.append("\(keys(end.leftOut)) could not be read when the dump was made, and \(end.leftOut == 1 ? "is" : "are") not in it.")
        }
        if header.isClusterNode { warnings.append("It has the keys of one node of a cluster, not of all of them.") }
        if header.lacksMemberExpirations { warnings.append(RedisDumpHeader.memberExpirationsWarning) }
        if summary.expired > 0 { warnings.append("\(keys(summary.expired)) of the dump already expired. A restore leaves out expired keys.") }
        if !summary.uncommonTypes.isEmpty {
            warnings.append("Some keys are of types that not every server knows: \(summary.uncommonTypes.sorted().joined(separator: ", ")).")
        }
        return DumpInspection(format: .redisKeys, engine: .redis, source: header.source, database: String(header.database), items: end.keys,
                              warnings: warnings)
    }

    struct Summary: Sendable {
        var header: RedisDumpHeader
        var end: RedisDumpEnd
        /// Keys that expired by the clock of this Mac.
        var expired = 0
        /// A few of them.
        var uncommonTypes: Set<String> = []
    }

    private static let commonTypes: Set<String> = ["string", "hash", "list", "set", "zset", "stream"]
    private static let maximumUncommonTypes = 10

    /// The same for a restore, which must not start with a file that it cannot finish.
    static func check(_ input: DumpReader, progress: @escaping DumpProgressHandler) async throws -> Summary {
        var meter = ProgressMeter(progress)
        var scanner = try RedisDumpScanner(input)
        var expired = 0
        var uncommonTypes: Set<String> = []
        let now = ServerClock.local.now
        while let entry = try scanner.next() {
            if let expiration = entry.expiresAt, expiration <= now { expired += 1 }
            if !commonTypes.contains(entry.type), uncommonTypes.count < maximumUncommonTypes { uncommonTypes.insert(entry.type) }
            while try scanner.nextPart() != nil {
                if meter.report(DumpProgress(current: "Checking the file", bytes: scanner.offset, totalBytes: input.size)) { await Task.yield() }
            }
        }
        guard let end = scanner.end else { throw RedisDumpScanner.cut }
        return Summary(header: scanner.header, end: end, expired: expired, uncommonTypes: uncommonTypes)
    }

    static func keys(_ count: Int) -> String { count == 1 ? "1 key" : "\(count) keys" }
}

/// The first line.
struct RedisDumpHeader: Sendable, Hashable, Decodable {
    static let version = 1
    /// How every version starts, so that a file can be recognized by its first bytes.
    static let signature = #"{"format":"redisdump","version":"#

    var product: String
    var serverVersion: String
    var database: Int
    /// The other nodes of the cluster have more keys.
    var isClusterNode: Bool

    private enum CodingKeys: String, CodingKey { case product, serverVersion, database, isClusterNode = "clusterNode" }

    /// KeyDB can give an expiration to one member of a key (`EXPIREMEMBER`). It saves them in its own files and leaves them out of `DUMP`,
    /// with no sign of it and no way to list them: https://github.com/Snapchat/KeyDB/blob/main/src/cluster.cpp
    var lacksMemberExpirations: Bool { product == "KeyDB" }
    static let memberExpirationsWarning = "KeyDB does not give the expirations of single members (EXPIREMEMBER) with the value of a key. "
        + "The dump does not have them, and after a restore those members never expire."

    /// For example `Redis 7.4.0`.
    var source: String { serverVersion.isEmpty ? product : "\(product) \(serverVersion)" }

    /// Names come from the server, and never need escaping once they are plain.
    func line(createdAt date: Date) -> String {
        Self.signature + "\(Self.version)," + #""product":"\#(product.plain)","serverVersion":"\#(serverVersion.plain)","database":\#(database),"#
            + #""clusterNode":\#(isClusterNode),"createdAt":"\#(date.formatted(.iso8601))"}"# + "\n"
    }
}

/// The last line. A file without it is cut.
struct RedisDumpEnd: Sendable, Hashable {
    static let signature = #"{"end":true,"keys":"#

    var keys: Int
    /// Keys of the database that could not be read, so the dump does not have them.
    var leftOut: Int

    /// Everything before the checksum, which covers this too.
    var start: String { Self.signature + "\(keys),\"leftOut\":\(leftOut)," }

    static func checksum(_ digest: SHA256.Digest) -> String { #""sha256":"\#(digest.map { String(format: "%02x", $0) }.joined())"}"# + "\n" }
}

extension String {
    static let maximumPlainLength = 64

    /// Printable ASCII that JSON does not escape, and not too long to show.
    var isPlain: Bool { utf8.count <= Self.maximumPlainLength && utf8.allSatisfy(Self.isPlain) }
    var plain: String { String(decoding: utf8.prefix(Self.maximumPlainLength).map { Self.isPlain($0) ? $0 : UInt8(ascii: "?") }, as: UTF8.self) }

    private static func isPlain(_ byte: UInt8) -> Bool { (0x20...0x7E).contains(byte) && byte != UInt8(ascii: "\"") && byte != UInt8(ascii: "\\") }
}

/// Tells how the work goes, but not for every key.
struct ProgressMeter {
    private static let interval = Duration.milliseconds(100)
    private let handler: DumpProgressHandler
    private var last: ContinuousClock.Instant?

    init(_ handler: @escaping DumpProgressHandler) { self.handler = handler }

    /// True if it was time to tell. `isLast` is always told.
    @discardableResult
    mutating func report(_ progress: DumpProgress, isLast: Bool = false) -> Bool {
        let now = ContinuousClock.now
        if !isLast, let last, now - last < Self.interval { return false }
        last = now
        handler(progress)
        return true
    }
}
