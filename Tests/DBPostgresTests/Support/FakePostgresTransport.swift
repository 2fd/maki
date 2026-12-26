import Foundation
import Network

/// Reads the fields of a message from the client.
final class Fields {
    private var data: Data
    init(_ data: Data) { self.data = Data(data) }

    func take(_ count: Int) -> Data {
        defer { data = Data(data.dropFirst(count)) }
        return Data(data.prefix(count))
    }
    func byte() -> Character { take(1).first.map { Character(Unicode.Scalar($0)) } ?? "\0" }
    func int16() -> Int { Int(Int16(truncatingIfNeeded: take(2).reduce(0) { $0 << 8 | Int($1) })) }
    func int32() -> Int { Int(Int32(truncatingIfNeeded: take(4).reduce(0) { $0 << 8 | Int($1) })) }
    func string() -> String {
        let text = take(data.firstIndex(of: 0) ?? data.count)
        _ = take(1)
        return String(decoding: text, as: UTF8.self)
    }
    func rest() -> Data { take(data.count) }
}

/// Below TLS: takes the SSLRequest and answers `S`.
final class SSLRequestFramer: NWProtocolFramerImplementation {
    static let label = "FakePostgresSSLRequest"
    static let definition = NWProtocolFramer.Definition(implementation: SSLRequestFramer.self)

    init(framer: NWProtocolFramer.Instance) {}
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var request = Data()
        _ = framer.parseInput(minimumIncompleteLength: 8, maximumLength: 8) { bytes, _ in
            guard let bytes, bytes.count == 8 else { return 0 }
            request = Data(bytes)
            return 8
        }
        guard request.count == 8 else { return 8 }
        guard request == Data(hex: "00 00 00 08 04 d2 16 2f") else {
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        }
        // Before the client can go on. What it sends while the server is still here could stay without a reader.
        framer.passThroughInput()
        framer.writeOutput(data: Data("S".utf8))
        framer.passThroughOutput()
        framer.markReady()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
