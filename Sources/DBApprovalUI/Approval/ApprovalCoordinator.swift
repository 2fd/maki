import AppKit
import DBAgent
import Foundation

/// The requests that wait for the user, as this module needs them. `AgentBroker` is the real one.
public protocol PendingApprovals: AnyObject, Sendable {
    func pendingRequests() async -> AsyncStream<Int>
    func denyPending(_ reason: DenialReason) async
}

extension AgentBroker: PendingApprovals {}

/// Shows what a model says until it is told to stop.
@MainActor
protocol ApprovalPresenter: AnyObject {
    /// Replaces what was shown. It reports to `model.visibilityChanged` whether the user can see it.
    func present(_ model: ApprovalModel)
    func dismiss()
}

/// Asks the user about each request with a floating panel and Touch ID (APR-1…APR-8). One request at a time, in order.
///
/// The only way to an approval is a successful authentication of macOS, and it is bound to the digest of the request that
/// the panel was made from.
@MainActor
public final class ApprovalCoordinator: ApprovalAuthority {
    /// For how long the user may still be answering a panel that went away by itself.
    private static let replacementWindow: TimeInterval = 10

    private struct Entry {
        let id: Int
        let request: ApprovalRequest
        let allowsPassword: Bool
        let continuation: CheckedContinuation<ApprovalDecision, Never>
    }

    private let authenticator: BiometricAuthenticator
    private let policies: any AgentPolicyProviding
    private let time: Timekeeper
    private let presenter: any ApprovalPresenter
    private weak var pending: (any PendingApprovals)?
    private var counting: Task<Void, Never>?
    private var pendingCount = 0
    private var entries: [Entry] = []
    /// The model of the first entry, or the notice that the last one left behind.
    private var shown: (id: Int, model: ApprovalModel)?
    private var lastID = 0
    /// When the panel went away by itself, because its request was withdrawn or expired.
    private var lastUnanswered: Date?

    public convenience init(authenticator: BiometricAuthenticator, policies: any AgentPolicyProviding) {
        self.init(authenticator: authenticator, policies: policies, time: .system, presenter: PanelPresenter())
    }

    init(authenticator: BiometricAuthenticator, policies: any AgentPolicyProviding, time: Timekeeper, presenter: any ApprovalPresenter) {
        self.authenticator = authenticator
        self.policies = policies
        self.time = time
        self.presenter = presenter
    }

    /// The broker needs the coordinator to be created, so it comes later. Without it there is no count, and "Deny all"
    /// reaches only the requests that are already here.
    public func connect(to pending: some PendingApprovals) {
        self.pending = pending
        counting?.cancel()
        counting = Task { [weak self, weak pending] in
            guard let counts = await pending?.pendingRequests() else { return }
            for await count in counts { self?.countChanged(count) }
        }
    }

    public func requestApproval(for request: ApprovalRequest) async -> ApprovalDecision {
        let allowsPassword = await policies.currentPolicy().allowsPasswordFallback
        lastID += 1
        let id = lastID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .denied(.requesterDisconnected)) }
                entries.append(Entry(id: id, request: request, allowsPassword: allowsPassword, continuation: continuation))
                showNext()
                updateCount()
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(id) }
        }
    }

    // MARK: -

    private func showNext() {
        guard let next = entries.first, shown?.id != next.id else { return }
        let isReplacement = lastUnanswered.map { time.now().timeIntervalSince($0) < Self.replacementWindow } ?? false
        let model = ApprovalModel(next.request, authenticator: authenticator, allowsPassword: next.allowsPassword, time: time, isReplacement: isReplacement,
                                  denyOthers: { [weak self] in await self?.denyOthers(than: next.id) },
                                  completion: { [weak self] in self?.answer(next.id, $0) })
        // It may have expired while it waited.
        guard entries.first?.id == next.id else { return }
        model.onClose = { [weak self] in self?.closeNotice(next.id) }
        shown = (next.id, model)
        presenter.present(model)
    }

    private func answer(_ id: Int, _ decision: ApprovalDecision) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let entry = entries.remove(at: index)
        if let shown, shown.id == id {
            let isUnanswered = [.denied(.requesterDisconnected), .denied(.expired)].contains(decision) && !shown.model.isDenyingAll
            lastUnanswered = isUnanswered ? time.now() : nil
            // The user has to know why nothing could be approved, so that panel stays until they close it.
            if decision != .denied(.authenticationUnavailable) {
                self.shown = nil
                presenter.dismiss()
            }
        }
        entry.continuation.resume(returning: decision)
        showNext()
        updateCount()
    }

    private func closeNotice(_ id: Int) {
        guard shown?.id == id else { return }
        shown = nil
        presenter.dismiss()
    }

    private func withdraw(_ id: Int) {
        if let shown, shown.id == id { shown.model.withdraw() } else { answer(id, .denied(.requesterDisconnected)) }
    }

    private func denyOthers(than id: Int) async {
        await pending?.denyPending(.deniedByUser)
        for entry in entries where entry.id != id { answer(entry.id, .denied(.deniedByUser)) }
    }

    private func countChanged(_ count: Int) {
        pendingCount = count
        updateCount()
    }

    private func updateCount() { shown?.model.waitingCount = max(0, pendingCount - 1, entries.count - 1) }
}
