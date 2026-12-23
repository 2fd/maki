import DBCore
import Darwin
import Foundation
import Testing
@testable import DBAgent

/// The JSON of the protocol and the frames around it.
struct WireTests {
    // MARK: Values

    static let values: [DBValue] = [
        .null, .bool(true), .bool(false), .int(.min), .int(.max), .int(0), .uint(.max), .uint(9_007_199_254_740_993),
        .double(0.1), .double(-0.0), .double(5e-324), .double(.greatestFiniteMagnitude), .double(.infinity), .double(-.infinity),
        .decimal("0.10"), .decimal("123456789012345678901234567890.123456789"), .decimal("NaN"),
        .text(""), .text("null"), .text("i5"), .text("\u{0301}starts with a mark"), .text("a\0b\n\"\\/é👩‍💻\u{2028}\u{202E}"),
        .bytes(Data()), .bytes(Data([0, 255, 128])), .temporal("2024-01-31 23:59:59.123456+00"), .json("{\"a\": 1.0}"),
    ]

    @Test func valuesKeepEveryDigit() async throws {
        let result = AgentResult(results: [ResultSet(columns: [ResultColumn(name: "v", typeName: "any", kind: .json)], rows: Self.values.map { [$0] },
                                                     affectedRows: 3, commandTag: "OK", duration: .milliseconds(1_250), isTruncated: true,
                                                     notices: ["careful"], documents: ["{}"])], notes: ["n"])
        let data = try WireCoding.encode(ServerMessage.reply(.result(result)))
        guard case .reply(.result(let copy)) = try WireCoding.decode(ServerMessage.self, from: data) else {
            throw NeverHappened(description: "It is not a result")
        }
        #expect(copy == result)
        // `==` says that both zeros are equal.
        #expect(copy.results[0].rows[9] == [.double(-0.0)])
        guard case .double(let zero) = copy.results[0].rows[9][0] else { throw NeverHappened(description: "It is not a double") }
        #expect(zero.sign == .minus)
        #expect(!copy.results[0].rows.contains { row in row.contains { if case .double(let number) = $0 { number.isNaN } else { false } } })
    }

    @Test func notANumberSurvives() throws {
        guard case .double(let number)? = WireValue.decode(WireValue.encode(.double(.nan))) else { throw NeverHappened(description: "It is not a double") }
        #expect(number.isNaN)
    }

    /// The JSON is documented, and other programs may depend on it.
    @Test func theFormOfEachValueIsStable() throws {
        let row: ResultRow = [.null, .bool(true), .int(-5), .uint(5), .double(0.1), .decimal("1.10"), .text("Hello"), .bytes(Data([0, 255])),
                              .temporal("2024-01-31"), .json("{\"a\":1}")]
        #expect(row.map(WireValue.encode) == [nil, "b1", "i-5", "u5", "d0.1", "n1.10", "tHello", "xAP8=", "c2024-01-31", "j{\"a\":1}"])
    }

    @Test(arguments: ["", "i", "i1.5", "i9223372036854775808", "u-1", "b2", "dx", "x*", "z1", "é", "\u{0301}"])
    func valuesThatDoNotExistAreRefused(_ text: String) {
        #expect(WireValue.decode(text) == nil)
    }

    /// The trimmer trusts these sizes to keep the reply under the limit of a message.
    @Test func sizesAreNeverTooSmall() throws {
        var generator = SplitMix(seed: 7)
        let alphabet = Array("ab\"\\/\u{0}\u{1}\u{8}\t\n\u{1F}\u{7F}\u{80}é漢👩\u{2028}\u{2029}").map(String.init)
        for _ in 0..<300 {
            let row: ResultRow = (0..<Int.random(in: 0...6, using: &generator)).map { _ in
                let text = (0..<Int.random(in: 0...20, using: &generator)).map { _ in alphabet.randomElement(using: &generator) ?? "" }.joined()
                return [.text(text), .json(text), .decimal(text), .temporal(text), .bytes(Data(text.utf8)), .null, .bool(false), .int(.min), .uint(.max),
                        .double(-.greatestFiniteMagnitude), .double(-5e-324)].randomElement(using: &generator) ?? .null
            }
            let document = Bool.random(using: &generator) ? alphabet.shuffled(using: &generator).joined() : nil
            func size(_ rows: [ResultRow]) throws -> Int {
                let documents = document.map { document in rows.map { _ in document } }
                return try WireCoding.encode(WireResultSet(ResultSet(rows: rows, documents: documents))).count
            }
            #expect(try size([row, row]) - size([row]) <= WireSize.of(row, document: document))
            let header = ResultSet(columns: [ResultColumn(name: document ?? "", typeName: document ?? "", kind: .enumeration)], affectedRows: .max,
                                   commandTag: document, duration: .seconds(1) / 3, notices: [document ?? ""])
            #expect(try WireCoding.encode(WireResultSet(header)).count <= WireSize.ofHeader(header))
        }
    }

    // MARK: Messages

    @Test(arguments: [
        AgentRequest.status, .connections, .run(AgentJob(connection: "a", operation: .query(statement: "SELECT\n1"))),
        .run(AgentJob(connection: "a", operation: .schema(object: nil))),
        .run(AgentJob(connection: "a", operation: .schema(object: "t"), database: "d", reason: "r", rowLimit: 5, timeout: .milliseconds(1_500))),
        .run(AgentJob(connection: "a", operation: .dump())), .run(AgentJob(connection: "a", operation: .dump(format: .sql, objects: ["t", "s.\"u v\""], content: .dataOnly), timeout: .seconds(3_600))),
        .run(AgentJob(connection: "a", operation: .restore(RestoreOptions()))), .run(AgentJob(connection: "a", operation: .restore(RestoreOptions(replacesExisting: true, skipsOwnership: false)))),
    ])
    func requestsSurviveTheTrip(_ request: AgentRequest) throws {
        guard case .request(let copy) = try WireCoding.decode(ClientMessage.self, from: try WireCoding.encode(ClientMessage.request(request))) else {
            throw NeverHappened(description: "It is not a request")
        }
        #expect(copy == request)
    }

    @Test func whatIsLeftOutHasDefaults() throws {
        let json = Data(#"{"type":"query","connection":"a","statement":"SELECT 1","unknown":[1]}"#.utf8)
        guard case .request(let request) = try WireCoding.decode(ClientMessage.self, from: json) else { throw NeverHappened(description: "It is not a request") }
        #expect(request == .run(AgentJob(connection: "a", operation: .query(statement: "SELECT 1"), rowLimit: 1_000, timeout: nil)))
        let restore = Data(#"{"type":"restore","connection":"a"}"#.utf8)
        guard case .request(let safe) = try WireCoding.decode(ClientMessage.self, from: restore) else { throw NeverHappened(description: "It is not a request") }
        #expect(safe == .run(AgentJob(connection: "a", operation: .restore(RestoreOptions(replacesExisting: false, skipsOwnership: true)))))
    }

    @Test(arguments: [
        "", "null", "[]", "{}", #"{"type":"drop"}"#, #"{"type":"query","connection":"a"}"#, #"{"type":"query","statement":"SELECT 1"}"#,
        #"{"type":"query","connection":"a","statement":"SELECT 1","timeoutSeconds":1e300}"#,
        #"{"type":"query","connection":"a","statement":"SELECT 1","timeoutSeconds":-1}"#,
        #"{"type":"query","connection":"a","statement":"SELECT 1","rowLimit":99999999999999999999}"#,
        #"{"type":"query","connection":"a","statement":"SELECT 1","rowLimit":1.5}"#,
        #"{"type":"dump","connection":"a","format":"tar"}"#, #"{"type":"dump","connection":"a","objects":"t"}"#, #"{"type":"dump","connection":"a","content":"some"}"#,
        #"{"type":"restore","connection":"a","replacesExisting":1}"#, #"{"type":"restore"}"#, #"{"type":"query","connection":{},"statement":"SELECT 1"}"#, "{\"type\":\"status\"", "\u{0}\u{1}",
        String(repeating: "[", count: 100_000), #"{"type":"query","connection":"# + String(repeating: "[", count: 100_000),
    ])
    func malformedRequestsAreRefused(_ json: String) {
        let error = #expect(throws: AgentError.self) { try WireCoding.decode(ClientMessage.self, from: Data(json.utf8)) }
        #expect(error?.code == .malformedRequest)
    }

    /// CLI-1: nothing else about a connection may leave, not even in a new field.
    @Test func listedConnectionsHaveFiveFields() throws {
        let connection = AgentConnection(alias: "a", name: "A", engine: .mysql, environment: .production, access: .readWrite)
        let object = try #require(try JSONSerialization.jsonObject(with: WireCoding.encode(ServerMessage.reply(.connections([connection])))) as? [String: Any])
        #expect(Set(object.keys) == ["type", "connections"])
        let fields = try #require((object["connections"] as? [[String: String]])?.only)
        #expect(fields == ["alias": "a", "name": "A", "engine": "mysql", "service": "mysql", "environment": "production", "access": "readWrite"])
    }

    @Test(arguments: [
        AgentProgress.readingFile, .waitingForUnlock, .waitingForApproval, .connecting, .running, .transferring(DumpProgress()),
        .transferring(DumpProgress(current: "public.orders", completedObjects: 3, totalObjects: 9, bytes: .max, totalBytes: 5)),
    ])
    func progressSurvivesTheTrip(_ progress: AgentProgress) throws {
        guard case .progress(let copy, limit: .seconds(9)) = try WireCoding.decode(ServerMessage.self, from: try WireCoding.encode(ServerMessage.progress(progress, limit: .seconds(9)))) else {
            throw NeverHappened(description: "It is not a progress")
        }
        #expect(copy == progress)
    }

    @Test(arguments: [nil, 12]) func transfersSurviveTheTrip(_ items: Int?) throws {
        let transfer = AgentTransfer(path: "/tmp/ñ \"x\"\n.sql", format: .sql, bytes: .max, objects: 3, items: items, warnings: ["No privileges."])
        guard case .reply(.transfer(let copy)) = try WireCoding.decode(ServerMessage.self, from: try WireCoding.encode(ServerMessage.reply(.transfer(transfer)))) else {
            throw NeverHappened(description: "It is not a transfer")
        }
        #expect(copy == transfer)
    }

    @Test func errorsSurviveTheTrip() throws {
        for code in AgentErrorCode.allCases {
            let error = AgentError(code, "m", reasons: ["a", "b"], server: ServerError(message: "s", code: "1", detail: "d", hint: "h", position: 4))
            guard case .error(let copy) = try WireCoding.decode(ServerMessage.self, from: try WireCoding.encode(ServerMessage.error(error))) else {
                throw NeverHappened(description: "It is not an error")
            }
            #expect(copy == error)
        }
        guard case .error(let unknown) = try WireCoding.decode(ServerMessage.self, from: Data(#"{"type":"error","code":"new","message":"m","reasons":[]}"#.utf8)) else {
            throw NeverHappened(description: "It is not an error")
        }
        #expect(unknown == AgentError(.internalError, "m"))
    }

    /// CLI-4. Scripts depend on both columns.
    @Test func codesAndExitStatusesAreStable() {
        let expected: [String: Int32] = [
            "connection_failed": 1, "server_error": 1, "syntax_error": 1, "unsupported": 1, "file_error": 1, "internal_error": 1,
            "malformed_request": 2, "message_too_large": 2, "connection_not_found": 2, "invalid_file": 2,
            "denied": 3, "expired": 3, "queue_full": 3, "connection_changed": 3, "approval_mismatch": 3, "terms_changed": 3, "authentication_unavailable": 3, "app_locked": 3,
            "requester_disconnected": 3, "stopped_by_user": 3, "blocked_by_policy": 4, "agent_access_paused": 4,
            "app_not_running": 5, "app_unreachable": 5, "unsupported_protocol": 5, "too_many_clients": 5, "timeout": 6, "outcome_unknown": 7,
        ]
        #expect(Dictionary(uniqueKeysWithValues: AgentErrorCode.allCases.map { ($0.rawValue, $0.exitCode) }) == expected)
    }

    // MARK: Frames

    @Test(arguments: [0, 1, 65_535, 300_000, FrameChannel.maximumFrame])
    func framesOfAnySizeArriveWhole(_ size: Int) async throws {
        let (a, b) = connectedPair()
        let sender = FrameChannel(owning: a), receiver = FrameChannel(owning: b)
        let body = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        async let sent: Void = sender.send(body)
        #expect(try await receiver.receive() == body)
        try await sent
    }

    @Test func aFrameCanArriveByteByByte() async throws {
        let (a, b) = connectedPair()
        let receiver = FrameChannel(owning: b)
        defer { close(a) }
        async let received = receiver.receive()
        for byte in [0, 0, 0, 3, 1, 2, 3] as [UInt8] {
            #expect(write(a, [byte], 1) == 1)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(try await received == Data([1, 2, 3]))
    }

    @Test(arguments: [[0, 64, 0, 1], [255, 255, 255, 255], [128, 0, 0, 0]] as [[UInt8]])
    func anEnormousLengthIsRefusedAtOnce(_ header: [UInt8]) async throws {
        let (a, b) = connectedPair()
        let receiver = FrameChannel(owning: b)
        defer { close(a) }
        #expect(write(a, header, 4) == 4)
        await #expect(throws: ChannelError.messageTooLarge) { try await receiver.receive() }
    }

    @Test(arguments: [[], [0, 0], [0, 0, 0, 9, 1, 2]] as [[UInt8]])
    func aCutFrameIsADisconnection(_ bytes: [UInt8]) async throws {
        let (a, b) = connectedPair()
        let receiver = FrameChannel(owning: b)
        #expect(write(a, bytes, bytes.count) == bytes.count)
        close(a)
        await #expect(throws: ChannelError.disconnected) { try await receiver.receive() }
    }

    @Test func sendingToNobodyFailsWithoutASignal() async throws {
        let (a, b) = connectedPair()
        let sender = FrameChannel(owning: a)
        close(b)
        await #expect(throws: ChannelError.disconnected) { try await sender.send(Data([1])) }
        await #expect(throws: ChannelError.messageTooLarge) { try await sender.send(Data(count: FrameChannel.maximumFrame + 1)) }
    }

    /// macOS does not let anyone turn SIGPIPE off on a socket whose other end already closed. A client that connects and leaves at
    /// once would kill the app with its first message.
    @Test func aPeerThatLeftBeforeWeLookedIsHarmless() async throws {
        let (a, b) = connectedPair()
        close(b)
        let sender = FrameChannel(owning: a)
        await #expect(throws: ChannelError.disconnected) { try await sender.send(Data([1])) }
        sender.sendWithoutWaiting(Data([1]))
    }

    @Test func waitingStopsWhenItIsCancelled() async throws {
        let (a, b) = connectedPair()
        let sender = FrameChannel(owning: a), receiver = FrameChannel(owning: b)
        let receiving = Task { try await receiver.receive() }
        // Nobody reads, so the buffers fill up.
        let sending = Task { try await sender.send(Data(count: FrameChannel.maximumFrame)); try await sender.send(Data(count: FrameChannel.maximumFrame)) }
        _ = try await receiving.value
        sending.cancel()
        await #expect(throws: CancellationError.self) { try await sending.value }
        let end = Task { await sender.waitForEnd() }
        end.cancel()
        await end.value
    }
}

/// Repeatable random numbers.
struct SplitMix: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
