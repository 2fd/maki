import Foundation

/// Questions for the user, one at a time and in order of arrival (APR-7).
///
/// A question ends with the first of: its answer, its expiry, the requester going away, or `denyAll`. An answer that comes
/// later is dropped. The next question waits until the prompt of the previous one returned, so two are never on screen.
actor PromptQueue {
    enum Subject { case unlock, approval }
    /// Returns `nil` to go ahead. It must return soon after its task is cancelled.
    typealias Prompt = @Sendable () async -> DenialReason?

    private struct Entry {
        let id: UUID
        let subject: Subject
        let deadline: ContinuousClock.Instant
        let prompt: Prompt
        /// `nil` once it ended. The entry stays while its prompt is still on screen.
        var continuation: CheckedContinuation<DenialReason?, Never>?
        var timer: Task<Void, Never>?
    }

    private var entries: [Entry] = []
    private var onScreen: (id: UUID, task: Task<Void, Never>)?
    private var observers: [UUID: AsyncStream<Int>.Continuation] = [:]

    var count: Int { entries.count }

    func ask(_ subject: Subject, limit: Duration, capacity: Int, prompt: @escaping Prompt) async -> DenialReason? {
        guard entries.count < capacity else { return .queueFull }
        let id = UUID(), deadline = ContinuousClock.now + limit
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = Task {
                    guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                    end(id, with: .expired)
                }
                entries.append(Entry(id: id, subject: subject, deadline: deadline, prompt: prompt, continuation: continuation, timer: timer))
                showNext()
                publishCount()
            }
        } onCancel: {
            Task { await end(id, with: .requesterDisconnected) }
        }
    }

    /// `nil` denies every question.
    func denyAll(_ subject: Subject?, reason: DenialReason) {
        for entry in entries where subject == nil || entry.subject == subject { end(entry.id, with: reason) }
    }

    /// The current count and every change after it.
    func counts() -> AsyncStream<Int> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        observers[id] = continuation
        continuation.yield(entries.count)
        return stream
    }

    // MARK: -

    private func showNext() {
        guard onScreen == nil, let next = entries.first else { return }
        let task = Task {
            let answer = await next.prompt()
            close(next, with: answer)
        }
        onScreen = (next.id, task)
    }

    private func close(_ entry: Entry, with answer: DenialReason?) {
        // The timer may be late, for example right after the Mac wakes up.
        end(entry.id, with: ContinuousClock.now < entry.deadline ? answer : answer ?? .expired)
        onScreen = nil
        entries.removeAll { $0.id == entry.id }
        showNext()
        publishCount()
    }

    private func end(_ id: UUID, with answer: DenialReason?) {
        guard let index = entries.firstIndex(where: { $0.id == id }), let continuation = entries[index].continuation else { return }
        entries[index].continuation = nil
        entries[index].timer?.cancel()
        if onScreen?.id == id {
            onScreen?.task.cancel()
        } else {
            entries.remove(at: index)
            publishCount()
        }
        continuation.resume(returning: answer)
    }

    private func publishCount() {
        for observer in observers.values { observer.yield(entries.count) }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
}
