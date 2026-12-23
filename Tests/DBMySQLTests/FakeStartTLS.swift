import Foundation
import Network

/// The server side of `Protocol::SSLRequest`: greets, waits for the 32 bytes of the request and steps aside for TLS.
final class ServerStartTLS: NWProtocolFramerImplementation {
    static let label = "FakeMySQLStartTLS"
    static let definition = NWProtocolFramer.Definition(implementation: ServerStartTLS.self)
    private static let requestLength = 4 + 32
    private let greeting: Data

    init(framer: NWProtocolFramer.Instance) { greeting = framer.options["greeting"] as? Data ?? Data() }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: greeting)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var isRequest = false
        _ = framer.parseInput(minimumIncompleteLength: Self.requestLength, maximumLength: Self.requestLength) { bytes, _ in
            guard let bytes, bytes.count == Self.requestLength else { return 0 }
            // Length 32, sequence number 1, and CLIENT_SSL and CLIENT_PROTOCOL_41 set.
            isRequest = Array(bytes[..<4]) == [32, 0, 0, 1] && bytes[5] & 0x0A == 0x0A
            return Self.requestLength
        }
        guard isRequest else { return Self.requestLength }
        framer.markReady()
        var rest = 0
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, _ in
            rest = bytes?.count ?? 0
            return 0
        }
        if rest > 0 { _ = framer.deliverInputNoCopy(length: rest, message: .init(instance: framer), isComplete: false) }
        framer.passThroughInput()
        framer.passThroughOutput()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
