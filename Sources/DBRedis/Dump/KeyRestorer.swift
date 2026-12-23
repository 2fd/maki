import DBCore
import Foundation

/// Writes the keys of a dump to the database of a connection. Redis cannot undo them, so however it ends, it says how far it got (DMP-9).
struct KeyRestorer {
    /// Keys sent before waiting for the answers.
    private static let maximumBatch = 500
    private static let maximumBatchBytes = 8 << 20
    /// Bytes joined into one write.
    private static let sendSize = 1 << 20

    private let link: RedisLink
    private let replaces: Bool
    private let summary: RedisDumpFile.Summary
    private let server: ServerInfo
    private var meter: ProgressMeter

    private var clock = ServerClock.local
    /// Chosen before the first key: `ABSTTL`, which exists since Redis 5, and `REPLACE`, since Redis 3.
    private var options: [String]?
    private var usesAbsoluteTimes = false

    private var outgoing = Data()
    /// Whether part of the current batch was sent.
    private var isBatchOpen = false
    /// Keys, and bytes of their values, that the server did not answer about yet.
    private var unanswered = 0
    private var unansweredBytes = 0

    private var restored = 0
    private var existing = 0
    private var expired = 0
    private var failed = 0
    private var refusal: RedisError?
    /// Why it is useless to go on.
    private var failure: DBError?

    init(_ link: RedisLink, summary: RedisDumpFile.Summary, server: ServerInfo, replaces: Bool, progress: @escaping DumpProgressHandler) {
        self.link = link
        self.summary = summary
        self.server = server
        self.replaces = replaces
        meter = ProgressMeter(progress)
    }

    /// The file must have been checked: a mistake in it that is found here comes too late.
    mutating func run(_ input: DumpReader) async throws -> DumpReport {
        var scanner = try RedisDumpScanner(input)
        do {
            try await link.send([request("TIME")])
            clock = ServerClock(try await link.receive().value) ?? .local
            while let entry = try scanner.next() {
                if let expiration = entry.expiresAt, expiration <= clock.now {
                    expired += 1
                } else {
                    try await send(entry, from: &scanner)
                    if unanswered >= Self.maximumBatch || unansweredBytes >= Self.maximumBatchBytes { try await settle() }
                }
                report(scanner.offset, of: input)
            }
            try await settle()
        } catch {
            return try await interrupted(by: error, at: scanner.offset)
        }
        report(scanner.offset, of: input, isLast: true)
        return DumpReport(objects: 0, items: restored, bytes: input.size, warnings: warnings)
    }

    private mutating func report(_ offset: Int64, of input: DumpReader, isLast: Bool = false) {
        meter.report(DumpProgress(current: "Keys", completedObjects: restored + existing + expired + failed, totalObjects: summary.end.keys,
                                  bytes: offset, totalBytes: input.size), isLast: isLast)
    }

    private var warnings: [String] {
        var warnings: [String] = []
        if failed > 0 {
            let hint = refusal?.message.lowercased().contains("bad data format") == true ? " It may lack the module that their type needs." : ""
            warnings.append("\(RedisDumpFile.keys(failed)) could not be restored.\(refusal?.quoted ?? "")\(hint)")
        }
        if existing > 0 { warnings.append("\(RedisDumpFile.keys(existing)) already existed and \(existing == 1 ? "was" : "were") not replaced.") }
        if expired > 0 { warnings.append("\(RedisDumpFile.keys(expired)) had expired and \(expired == 1 ? "was" : "were") not restored.") }
        return warnings
    }

    // MARK: Sending

    private mutating func send(_ entry: RedisDumpScanner.Entry, from scanner: inout RedisDumpScanner) async throws {
        let options = if let options { options } else { try await chooseOptions(for: entry.key) }
        var expiration: Int64 = 0
        // Zero is no expiration.
        if let time = entry.expiresAt { expiration = usesAbsoluteTimes ? time : max(1, time - clock.now) }
        unanswered += 1
        unansweredBytes += entry.size
        append("*\(4 + options.count)\r\n$7\r\nRESTORE\r\n$\(entry.key.count)\r\n")
        outgoing.append(entry.key)
        append("\r\n$\(String(expiration).utf8.count)\r\n\(expiration)\r\n$\(entry.size)\r\n")
        while let part = try scanner.nextPart() {
            outgoing.append(part)
            if outgoing.count >= Self.sendSize { try await flush() }
        }
        append("\r\n" + options.map { "$\($0.utf8.count)\r\n\($0)\r\n" }.joined())
        if outgoing.count >= Self.sendSize { try await flush() }
    }

    private mutating func append(_ text: String) { outgoing.append(contentsOf: text.utf8) }

    private mutating func flush() async throws {
        guard !outgoing.isEmpty else { return }
        let continues = isBatchOpen
        isBatchOpen = true
        try await link.send(encoded: outgoing, continues: continues)
        outgoing.removeAll(keepingCapacity: true)
    }

    /// Finds out what the server understands, with a time and a value that no server accepts: options come first, so nothing is written.
    /// It is about a real key because some users may only write some of them.
    private mutating func chooseOptions(for key: Data) async throws -> [String] {
        for candidate in [["ABSTTL"], []] {
            let options = candidate + (replaces ? ["REPLACE"] : [])
            try await link.send([request("RESTORE", key, -1, "") + options.map { Data($0.utf8) }])
            guard case .error(let error) = try await link.receive().value else {
                throw DBError.protocolViolation("The server accepted a key without a value.")
            }
            if let failure = totalFailure(error) { throw failure }
            // Then the server did not get to look at the options.
            if Self.keyFailures.contains(error.code ?? ""), !candidate.isEmpty, server.isOlderThanAbsoluteTimes { continue }
            let message = error.message.lowercased()
            // The second one is of servers that take no options at all.
            if message.contains("syntax error") || message.contains("wrong number of arguments") { continue }
            self.options = options
            usesAbsoluteTimes = !candidate.isEmpty
            return options
        }
        throw DBError.unsupported("This server cannot replace keys. Restore without replacing, or delete them first.")
    }

    /// Codes of errors about where a key is or who may write it, which come before anything else of the command.
    private static let keyFailures: Set<String> = ["MOVED", "ASK", "CROSSSLOT", "TRYAGAIN", "NOPERM"]

    // MARK: Answers

    private mutating func settle() async throws {
        try await flush()
        try await readAnswers()
    }

    /// Reads all of them even when one says that it is useless to go on, to know which keys are in place.
    private mutating func readAnswers() async throws {
        while unanswered > 0 {
            let answer = try await link.receive().value
            unanswered -= 1
            switch answer {
            case .status("OK"): restored += 1
            case .error(let error) where error.isBusyKey: existing += 1
            case .error(let error):
                if let failure = totalFailure(error) {
                    self.failure = self.failure ?? failure
                } else {
                    failed += 1
                    refusal = refusal ?? error
                }
            default: throw DBError.protocolViolation("The server answered RESTORE in an unknown format.")
            }
        }
        (unansweredBytes, isBatchOpen) = (0, false)
        if let failure { throw failure }
    }

    /// Codes of errors about the server and not about a key.
    private static let totalFailures: Set<String> = ["OOM", "READONLY", "MISCONF", "LOADING", "NOAUTH", "MASTERDOWN", "NOREPLICAS", "CLUSTERDOWN", "BUSY"]

    /// `nil` if the other keys may go well.
    private func totalFailure(_ error: RedisError) -> DBError? {
        if error.isCommandUnavailable {
            return .unsupported("This server, or this user, cannot run RESTORE, which writes the value of a key.\(error.quoted)")
        }
        let message = error.message.lowercased()
        if message.contains("payload version") {
            // The checksum of the file was right, so the values are not damaged. All of them have the version of the server they come from.
            let source = summary.header.source
            let explanation = "\(server.name) cannot read keys of \(source): they come from a newer server, which writes them in another format."
            return .server(ServerError(message: "\(explanation) Restore them into \(source) or later.",
                                       detail: "The server said: \(error.message.asSentence)"))
        }
        // The server closes the connection after it.
        if message.hasPrefix("protocol error") {
            return .server(ServerError(message: error.message, code: error.code,
                                       hint: "A value may be longer than the server accepts. See proto-max-bulk-len in its configuration."))
        }
        return Self.totalFailures.contains(error.code ?? "") ? error.serverError() : nil
    }

    // MARK: Ending early

    private mutating func interrupted(by error: any Error, at offset: Int64) async throws -> DumpReport {
        var error = error as? DBError ?? .cancelled
        // Nothing of a batch that did not start to leave.
        if !isBatchOpen { unanswered = 0 }
        switch error {
        case .connection, .tls:
            // What the server said before leaving can still be read: which keys are in place, and sometimes the reason.
            try? await readAnswers()
            error = failure ?? error
        default: break
        }
        link.close()
        let isUntouched = restored == 0 && unanswered == 0
        let total = RedisDumpFile.keys(summary.end.keys)
        let certain = restored == 0 ? "No key was restored" : "\(restored) of \(total) \(restored == 1 ? "was" : "were") restored and stay"
        let doubt = unanswered == 0 ? "" : " Up to \(unanswered) more may be there too, because the server did not answer about them."
        guard error == .cancelled else { throw error.adding("\(certain).\(doubt)", isOutcomeUnknown: unanswered > 0) }
        guard !isUntouched else { throw error }
        let retry = replaces ? "" : " To go on, restore the file again: the keys in place stay as they are."
        return DumpReport(objects: 0, items: restored, bytes: offset, warnings: ["The restore was cancelled. \(certain).\(doubt)\(retry)"] + warnings)
    }
}

private extension ServerInfo {
    /// For example `Redis 7.4.0`.
    var name: String { [product, version].filter { !$0.isEmpty }.joined(separator: " ") }

    /// Redis 5 brought `ABSTTL`. The other products began later, or have versions of their own.
    var isOlderThanAbsoluteTimes: Bool {
        guard product == "Redis", let major = Int(version.prefix { $0 != "." }) else { return false }
        return major < 5
    }
}

private extension RedisError {
    /// The key exists. Before Redis 3 the error had no code of its own.
    var isBusyKey: Bool { code == "BUSYKEY" || message.lowercased().hasPrefix("target key name") }
}

private extension DBError {
    /// The same error with one more sentence, or with another kind if nobody knows what the server did.
    func adding(_ sentence: String, isOutcomeUnknown: Bool) -> DBError {
        func joined(_ text: String) -> String { "\(text.asSentence) \(sentence)" }
        switch self {
        case .server(var error):
            error.message = joined(error.message)
            return .server(error)
        case .connection(let text), .tls(let text), .timeout(let text):
            return isOutcomeUnknown ? .outcomeUnknown(joined(text)) : .connection(joined(text))
        case .file(let text): return .file(joined(text))
        case .protocolViolation(let text): return .protocolViolation(joined(text))
        case .unsupported(let text): return .unsupported(joined(text))
        default: return self
        }
    }
}
