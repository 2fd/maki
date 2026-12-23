import Darwin
import Dispatch
import Synchronization

struct Interrupted: Error, Hashable { var signal: Int32 }

/// Runs `body` in a task that the signals cancel, and waits for it to end. A second signal ends the process at once. The ones that whoever
/// started this process made it ignore, as `nohup` does, stay ignored.
///
/// Throws `Interrupted` only when the cancellation is what ended `body`: a reply that was already here counts.
func interruptible<Value: Sendable>(by signals: [Int32], _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let interruption = Interruption()
    var watches: [(number: Int32, source: any DispatchSourceSignal, previous: sig_t?)] = []
    for number in signals where !isIgnored(number) {
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            signal(number, SIG_DFL)
            interruption.receive(number)
        }
        // Dispatch starts to listen some time after `activate`. Until then the signal must keep its default action, which ends
        // the process: ignoring it would lose it.
        await withCheckedContinuation { continuation in
            source.setRegistrationHandler { continuation.resume() }
            source.activate()
        }
        watches.append((number, source, signal(number, SIG_IGN)))
    }
    defer {
        for watch in watches {
            watch.source.cancel()
            signal(watch.number, watch.previous)
        }
    }
    let task = Task { try await body() }
    interruption.whenReceived { task.cancel() }
    do {
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    } catch where error.isCancellation {
        guard let number = interruption.signal else { throw error }
        throw Interrupted(signal: number)
    }
}

private func isIgnored(_ signal: Int32) -> Bool {
    var action = sigaction()
    guard sigaction(signal, nil, &action) == 0 else { return false }
    return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
}

/// The signal may arrive before there is something to cancel.
private final class Interruption: Sendable {
    private let state = Mutex<(signal: Int32?, action: (@Sendable () -> Void)?)>((nil, nil))

    var signal: Int32? { state.withLock { $0.signal } }

    func receive(_ signal: Int32) {
        state.withLock {
            $0.signal = signal
            return $0.action
        }?()
    }

    func whenReceived(_ action: @escaping @Sendable () -> Void) {
        let isLate = state.withLock {
            $0.action = action
            return $0.signal != nil
        }
        if isLate { action() }
    }
}
