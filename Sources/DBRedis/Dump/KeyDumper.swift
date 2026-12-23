import DBCore
import Foundation

/// Copies every key of a database to a file, through one connection. It only sends commands that read, and the `MULTI` and `EXEC` around
/// the ones of a key.
struct KeyDumper {
    /// Keys asked for in one round trip.
    private static let maximumBatch = 500
    /// The server holds in memory the replies that did not leave yet, so this is what a batch may cost it, unless one key takes more.
    private static let maximumBatchBytes = 16 << 20
    /// Taken for each key when the server does not tell sizes.
    private static let assumedSize = 1 << 20
    private static let scanCount = 1000

    private enum Expiration {
        /// `PEXPIRETIME`, since Redis 7.
        case absolute
        /// `PTTL`, and `TIME` for what it counts from.
        case remaining
        /// `PTTL` alone, for users who may not run `TIME`.
        case remainingByLocalClock

        var commands: [String] {
            switch self {
            case .absolute: ["PEXPIRETIME"]
            case .remaining: ["PTTL", "TIME"]
            case .remainingByLocalClock: ["PTTL"]
            }
        }
    }

    private let link: RedisLink
    private let header: RedisDumpHeader
    /// Pages in a row with nothing new, after which the scan has no end.
    private let maximumIdlePages: Int
    private var file: RedisDumpWriter
    private var meter: ProgressMeter
    private var seen = RecentKeys()

    private var expiration = Expiration.absolute
    /// Whether the server has transactions, which make the value and the expiration of a key come from the same moment.
    private var isAtomic = true
    private var tellsSizes = true
    /// Keys of the database when the dump started.
    private var expectedKeys: Int?

    private var leftOut = 0
    private var refusal: RedisError?

    init(_ link: RedisLink, header: RedisDumpHeader, output: DumpWriter, maximumIdlePages: Int, progress: @escaping DumpProgressHandler) throws {
        self.link = link
        self.maximumIdlePages = maximumIdlePages
        self.header = header
        file = try RedisDumpWriter(output, header: header)
        meter = ProgressMeter(progress)
    }

    mutating func run() async throws -> DumpReport {
        try await learn()
        var cursor = Data("0".utf8)
        var idlePages = 0
        repeat {
            let page = try await scan(from: cursor)
            let keys = page.keys.filter { seen.insert($0) }
            try await copy(keys)
            cursor = page.cursor
            idlePages = keys.isEmpty ? idlePages + 1 : 0
            guard idlePages < maximumIdlePages else {
                throw DBError.unsupported("The server never finishes listing its keys, so they cannot be copied.")
            }
        } while cursor != Data("0".utf8)
        try file.finish(leftOut: leftOut)
        report(isLast: true)
        return DumpReport(objects: 0, items: file.keys, bytes: file.bytes, warnings: warnings)
    }

    private var warnings: [String] {
        var warnings = ["Redis has no snapshots: each key is as it was when it was read, and keys that changed during the dump may not match each other."]
        if leftOut > 0 {
            warnings.append("\(RedisDumpFile.keys(leftOut)) could not be read and \(leftOut == 1 ? "is" : "are") not in the dump." + (refusal?.quoted ?? ""))
        }
        if header.isClusterNode { warnings.append("This server is one node of a cluster. The dump does not have the keys of the other nodes.") }
        if header.lacksMemberExpirations { warnings.append(RedisDumpHeader.memberExpirationsWarning) }
        if !isAtomic { warnings.append("The server has no transactions, so a key that changed while it was read may have an expiration from another moment.") }
        if expiration == .remainingByLocalClock { warnings.append("The server does not tell its time, so expirations follow the clock of this Mac.") }
        return warnings
    }

    private mutating func report(isLast: Bool = false) {
        meter.report(DumpProgress(current: "Keys", completedObjects: file.keys, totalObjects: expectedKeys.map { max($0, file.keys) }, bytes: file.bytes),
                     isLast: isLast)
    }

    // MARK: What the server can do

    private mutating func learn() async throws {
        // It does not exist, so the answers are short.
        let key = UUID().uuidString
        let replies = try await ask([request("DUMP", key), request("PEXPIRETIME", key), request("TIME"), request("DBSIZE"), request("MULTI")])
        if case .error(let error) = replies[0], error.isCommandUnavailable {
            throw DBError.unsupported("This server, or this user, cannot run DUMP, which copies the value of a key.\(error.quoted)")
        }
        if case .error(let error) = replies[1], error.isCommandUnavailable {
            expiration = ServerClock(replies[2]) == nil ? .remainingByLocalClock : .remaining
        }
        expectedKeys = replies[3].integer.flatMap { $0 >= 0 ? Int(clamping: $0) : nil }
        isAtomic = replies[4] == .status("OK")
        if isAtomic, case .error(let error) = try await ask([request("EXEC")])[0] { throw error.serverError() }
    }

    private func ask(_ commands: [[Data]]) async throws -> [RESPValue] {
        try await link.send(commands)
        var replies: [RESPValue] = []
        for _ in commands { replies.append(try await link.receive().value) }
        return replies
    }

    // MARK: Listing

    private func scan(from cursor: Data) async throws -> (cursor: Data, keys: [Data]) {
        try await link.send([request("SCAN", cursor, "COUNT", Self.scanCount)])
        let reply = try await link.receive()
        if case .error(let error) = reply.value { throw error.serverError() }
        guard reply.cut == nil else { throw DBError.unsupported("The names of the keys are too long to list them.") }
        guard let parts = reply.value.elements, parts.count == 2, let next = parts[0].bytes, let keys = parts[1].elements else { throw Self.unknownFormat }
        return (next, keys.compactMap(\.bytes))
    }

    /// Bytes that each key may take in memory, which is close to what its value takes in the reply.
    private mutating func sizes(of keys: [Data]) async throws -> [Int] {
        guard tellsSizes, !keys.isEmpty else { return keys.map { max($0.count, Self.assumedSize) } }
        let replies = try await ask(keys.map { request("MEMORY", "USAGE", $0) })
        if case .error(let error) = replies[0], error.isCommandUnavailable { tellsSizes = false }
        return zip(keys, replies).map { key, reply in
            if case .error = reply { return max(key.count, Self.assumedSize) }
            return max(key.count, Int(clamping: reply.integer ?? 0))
        }
    }

    // MARK: Copying

    private mutating func copy(_ keys: [Data]) async throws {
        var batch: [Data] = []
        var bytes = 0
        for (key, size) in zip(keys, try await sizes(of: keys)) {
            let total = bytes.addingReportingOverflow(size)
            if !batch.isEmpty, batch.count == Self.maximumBatch || total.overflow || total.partialValue > Self.maximumBatchBytes {
                try await copy(batch: batch)
                (batch, bytes) = ([], 0)
            }
            batch.append(key)
            bytes += size
        }
        try await copy(batch: batch)
    }

    private mutating func copy(batch: [Data]) async throws {
        try await link.send(batch.flatMap(commands))
        for key in batch {
            try await copyReply(of: key)
            report()
        }
    }

    private func commands(for key: Data) -> [[Data]] {
        let questions = [request("TYPE", key)] + expiration.commands.map { $0 == "TIME" ? request($0) : request($0, key) } + [request("DUMP", key)]
        return isAtomic ? [request("MULTI")] + questions + [request("EXEC")] : questions
    }

    private mutating func copyReply(of key: Data) async throws {
        guard isAtomic else { return try await copyAnswers(about: key) }
        // MULTI, and each question joining the transaction. When one cannot, EXEC only says that something was wrong before.
        var refusal: RedisError?
        for _ in 0..<expiration.commands.count + 3 {
            if case .error(let error) = try await link.receive().value { refusal = refusal ?? error }
        }
        switch try await link.receiveToken() {
        case .open(.list):
            try await copyAnswers(about: key)
            guard try await link.receiveToken() == .close else { throw Self.unknownFormat }
        case .value(.error(let error)): leaveOut(refusal ?? error)
        default: throw Self.unknownFormat
        }
    }

    private enum Lifetime {
        case forever, until(Int64), gone
        case unknown(RedisError)
    }

    private mutating func copyAnswers(about key: Data) async throws {
        let type = try await link.receive().value.text ?? "unknown"
        let lifetime = try await lifetime()
        switch try await link.receiveToken() {
        case .value(.null): break
        case .value(.error(let error)): leaveOut(error)
        case .value(.string(let value)): try await write(key, type, lifetime, first: value, remaining: 0)
        case .part(let part, let remaining): try await write(key, type, lifetime, first: part, remaining: remaining)
        default: throw Self.unknownFormat
        }
    }

    private func lifetime() async throws -> Lifetime {
        let answer = try await link.receive().value
        let clock = expiration == .remaining ? ServerClock(try await link.receive().value) : .local
        if case .error(let error) = answer { return .unknown(error) }
        guard let milliseconds = answer.integer, let clock else { throw Self.unknownFormat }
        switch milliseconds {
        case 0...: return .until(expiration == .absolute ? milliseconds : clock.adding(milliseconds))
        case -1: return .forever
        default: return .gone
        }
    }

    private mutating func write(_ key: Data, _ type: String, _ lifetime: Lifetime, first: Data, remaining: Int) async throws {
        var expiresAt: Int64?
        var isWanted = true
        switch lifetime {
        case .forever: break
        case .until(let time): expiresAt = time
        // Without a transaction, it did not exist yet when the expiration was read.
        case .gone: isWanted = false
        case .unknown(let error):
            leaveOut(error)
            isWanted = false
        }
        let (size, overflow) = first.count.addingReportingOverflow(remaining)
        guard !overflow else { throw Self.unknownFormat }
        if isWanted {
            try file.begin(key: key, type: type, expiresAt: expiresAt, size: size)
            try file.append(first)
        }
        var remaining = remaining
        while remaining > 0 {
            guard case .part(let part, let rest) = try await link.receiveToken() else { throw Self.unknownFormat }
            remaining = rest
            guard isWanted else { continue }
            try file.append(part)
            report()
        }
        if isWanted { try file.end() }
    }

    private mutating func leaveOut(_ error: RedisError) {
        leftOut += 1
        refusal = refusal ?? error
    }

    private static let unknownFormat = DBError.protocolViolation("The server answered in an unknown format.")
}

extension RedisError {
    /// What the server said, to add after an explanation.
    var quoted: String {
        // The message of a redirection is only a slot and the address of the other node.
        if code == "MOVED" || code == "ASK" { return " The cluster keeps them in another node." }
        return " The server said: \(message.asSentence)"
    }
}

extension String {
    /// Ready for another sentence after it.
    var asSentence: String { hasSuffix(".") ? self : self + "." }
}
