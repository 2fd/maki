import DBCore
import Foundation
import Network
import Synchronization

/// The plaintext exchange that a protocol does before TLS on the same connection (STARTTLS).
///
/// Implement it as a value type: every connection attempt works on its own copy, so the initial value is the initial state.
public protocol StartTLSPrelude: Sendable {
    /// Sent as soon as TCP connects. Empty when the server talks first.
    var initialBytes: Data { get }

    /// Called when bytes arrive, with everything received and not consumed yet (indices start at 0).
    /// Remove what was understood. Anything left when returning `.upgrade` fails the connection: a man in the middle
    /// could have injected it to pass as encrypted data (CVE-2021-23222).
    mutating func consume(_ received: inout Data) -> StartTLSStep
}

public enum StartTLSStep: Sendable, Hashable {
    case needMore
    /// Answer and keep negotiating.
    case send(Data)
    /// Send these last plaintext bytes (may be empty) and start TLS. `captured` reaches the driver as `ByteStream.preludeData`.
    case upgrade(sending: Data, captured: Data)
    /// The server does not offer TLS.
    case refused
    case failed(String)
}

/// What one connection attempt learns below and inside TLS, where Network.framework only reports opaque errors.
final class TLSAttempt: Sendable {
    enum ServerAnswer: Sendable { case none, tls, other }

    struct Record: Sendable {
        var isTransportConnected = false
        var answer = ServerAnswer.none
        var isRefused = false
        var failure: DBError?
        /// What the prelude captured, by server address: racing connections to a name with several addresses each run it.
        var captures: [NWEndpoint?: Data] = [:]
        /// DER.
        var peerCertificate: Data?
        var isVerified = false
    }

    let prelude: (any StartTLSPrelude)?
    /// Milliseconds after which a server that ignores the TLS handshake counts as one without TLS.
    let silenceLimit: UInt64?
    private let record = Mutex(Record())

    init(prelude: (any StartTLSPrelude)?, silenceLimit: UInt64?) {
        self.prelude = prelude
        self.silenceLimit = silenceLimit
    }

    var snapshot: Record { record.withLock { $0 } }
    func update(_ change: (inout Record) -> Void) { record.withLock { change(&$0) } }
}

/// Sits between TCP and TLS. Runs the prelude, looks at the first byte of the server's TLS answer and then steps aside.
final class StartTLSFramer: NWProtocolFramerImplementation {
    static let label = "Maki.StartTLS"
    static let definition = NWProtocolFramer.Definition(implementation: StartTLSFramer.self)
    private static let attemptKey = "attempt"
    private static let maximumPreludeBytes = 65536
    private static let injection = DBError.tls("The server sent unencrypted data after agreeing to use TLS. The connection may be under attack.")

    static func options(for attempt: TLSAttempt) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options[attemptKey] = attempt
        return options
    }

    private enum Phase { case prelude, handshake, done }
    private let attempt: TLSAttempt?
    private var prelude: (any StartTLSPrelude)?
    private var phase: Phase
    private var pending = Data()

    init(framer: NWProtocolFramer.Instance) {
        attempt = framer.options[Self.attemptKey] as? TLSAttempt
        prelude = attempt?.prelude
        phase = prelude == nil ? .handshake : .prelude
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        attempt?.update { $0.isTransportConnected = true }
        guard let prelude else {
            if let limit = attempt?.silenceLimit { framer.scheduleWakeup(wakeupTime: .milliseconds(limit)) }
            return .ready
        }
        if !prelude.initialBytes.isEmpty { framer.writeOutput(data: prelude.initialBytes) }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        switch phase {
        case .prelude: negotiate(framer)
        case .handshake: inspectAnswer(framer)
        case .done: break
        }
        return phase == .done ? 0 : 1
    }

    private func negotiate(_ framer: NWProtocolFramer.Instance) {
        var arrived = true
        while arrived {
            arrived = false
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: Self.maximumPreludeBytes) { bytes, _ in
                guard let bytes, !bytes.isEmpty else { return 0 }
                pending.append(contentsOf: bytes)
                arrived = true
                return bytes.count
            }
            guard pending.count <= Self.maximumPreludeBytes else {
                return fail(framer, .protocolViolation("The server sent too much data before TLS."))
            }
        }
        step(framer)
    }

    private func step(_ framer: NWProtocolFramer.Instance) {
        while phase == .prelude, !pending.isEmpty, var current = prelude {
            let available = pending.count
            let step = current.consume(&pending)
            pending = Data(pending)
            prelude = current
            switch step {
            case .needMore:
                return
            case .send(let data):
                framer.writeOutput(data: data)
                if pending.count == available { return }
            case .upgrade(let last, let captured):
                guard pending.isEmpty else { return fail(framer, Self.injection) }
                if !last.isEmpty { framer.writeOutput(data: last) }
                let remote = framer.remote
                attempt?.update { $0.captures[remote] = captured }
                phase = .handshake
                framer.markReady()
            case .refused:
                attempt?.update { $0.isRefused = true }
                stopNegotiating(framer)
            case .failed(let message):
                fail(framer, .connection(message))
            }
        }
    }

    private func inspectAnswer(_ framer: NWProtocolFramer.Instance) {
        var first: UInt8?
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { bytes, _ in
            first = bytes?.first
            return 0
        }
        guard let first else { return }
        // TLS records that can open an answer: alert (21) and handshake (22).
        let isTLS = first == 21 || first == 22
        attempt?.update { $0.answer = isTLS ? .tls : .other }
        guard isTLS else { return prelude == nil ? stopNegotiating(framer) : fail(framer, Self.injection) }
        phase = .done
        deliverReceived(framer)
        framer.passThroughInput()
        framer.passThroughOutput()
    }

    /// `passThroughInput` only covers what arrives from then on; what was looked at has to be passed up explicitly.
    private func deliverReceived(_ framer: NWProtocolFramer.Instance) {
        while true {
            var available = 0
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: Self.maximumPreludeBytes) { bytes, _ in
                available = bytes?.count ?? 0
                return 0
            }
            guard available > 0,
                  framer.deliverInputNoCopy(length: available, message: .init(instance: framer), isComplete: false) else { return }
        }
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ error: DBError) {
        attempt?.update { $0.failure = error }
        stopNegotiating(framer)
    }

    private func stopNegotiating(_ framer: NWProtocolFramer.Instance) {
        phase = .done
        framer.markFailed(error: .posix(.ECONNABORTED))
    }

    func wakeup(framer: NWProtocolFramer.Instance) {
        guard phase == .handshake else { return }
        attempt?.update { $0.isRefused = true }
        stopNegotiating(framer)
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        // Fails only when the connection is going away, which is reported through its state.
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
