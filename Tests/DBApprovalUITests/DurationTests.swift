import AppKit
import DBAgent
import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBApprovalUI

final class FakeKeeper: StandingApprovalKeeping {
    private let state: Mutex<[StandingApproval]>
    init(_ approvals: [StandingApproval]) { state = Mutex(approvals) }
    func standingApprovals() -> [StandingApproval] { state.withLock { $0 } }
    func endStandingApproval(_ id: StandingApproval.ID) { state.withLock { $0.removeAll { $0.id == id } } }
}

/// For how long the user approves (APR-9), and up to what (APR-10).
@MainActor
struct DurationTests {
    private func request(_ statement: String = "SELECT 1", _ suggested: ApprovalDuration? = nil, access: AgentAccess = .readOnly, anchor: PeerAnchor? = lastingAgent, on harness: ApprovalHarness) -> ApprovalRequest {
        var peer = makePeer(), connection = makeConnection(access: access)
        peer.anchor = anchor
        connection.approvalDuration = suggested
        return makeRequest(.query(statement: statement), on: connection, peer: peer, now: harness.clock.now)
    }

    /// Asks, lets the test choose, and puts the finger on the sensor.
    private func answer(_ request: ApprovalRequest, on harness: ApprovalHarness, choosing choice: ApprovalDuration? = nil) async throws -> ApprovalDecision {
        let answer = await harness.ask(request)
        await harness.clock.advance(.milliseconds(600))
        if let choice { harness.presenter.current?.choose(choice) }
        #expect(harness.presenter.current?.decision == nil, "Choosing approves nothing")
        try harness.device.answer(.succeeded)
        return await answer.value
    }

    @Test(arguments: ApprovalDuration.allCases)
    func theConnectionSaysWhichOneIsChosen(_ duration: ApprovalDuration) async throws {
        let harness = ApprovalHarness(), request = request("SELECT 1", duration, on: harness)
        #expect(try await answer(request, on: harness) == .approved(digest: request.digest, duration: duration))
    }

    /// Settings > CLI mode, unless the connection says something else, also if it is less.
    @Test func theSettingsSayItForTheOthers() async throws {
        let harness = ApprovalHarness(duration: .minutes30)
        for (own, expected) in [(nil, ApprovalDuration.minutes30), (.once, .once), (.untilQuit, .untilQuit)] as [(ApprovalDuration?, ApprovalDuration)] {
            let request = request("SELECT 1", own, on: harness)
            #expect(try await answer(request, on: harness) == .approved(digest: request.digest, duration: expected))
        }
        let unknown = request(anchor: nil, on: harness)
        #expect(try await answer(unknown, on: harness) == .approved(digest: unknown.digest))
    }

    @Test func theUserCanChooseAnother() async throws {
        let harness = ApprovalHarness(), request = request("SELECT 1", .hours2, on: harness)
        #expect(try await answer(request, on: harness, choosing: .once) == .approved(digest: request.digest))
        // The choice was for that request.
        let next = self.request("SELECT 2", .hours2, on: harness)
        #expect(try await answer(next, on: harness) == .approved(digest: next.digest, duration: .hours2))
    }

    /// Whatever the connection suggests.
    @Test func unknownRequestersAreApprovedOnce() async throws {
        let harness = ApprovalHarness(), request = request("SELECT 1", .untilQuit, access: .readWrite, anchor: nil, on: harness)
        #expect(request.durations == [.once] && request.levels == [.read])
        #expect(try await answer(request, on: harness) == .approved(digest: request.digest))
    }

    // MARK: Levels

    private static let update = "UPDATE t SET a = 1 WHERE b = 2", delete = "DELETE FROM t WHERE a = 1"

    /// What it needs, and what is over it and asks too.
    @Test func onlyWhatAsksCanBeChosen() {
        let harness = ApprovalHarness()
        for (statement, access, levels) in [
            ("SELECT 1", AgentAccess.readWrite, [AgentAction.read, .update, .delete]), (Self.update, .readWrite, [.update, .delete]), (Self.delete, .readWrite, [.delete]),
            ("SELECT 1", .readOnly, [.read]), ("SELECT 1", AgentAccess(read: .ask, update: .ask), [.read, .update]), (Self.update, AgentAccess(read: .allow, update: .ask, delete: .ask), [.update, .delete]),
        ] {
            #expect(request(statement, access: access, on: harness).levels == levels, "\(statement) \(access.summary)")
        }
    }

    @Test func aHigherLevelNeedsAWhile() async throws {
        let harness = ApprovalHarness(), request = request(access: .readWrite, on: harness), answer = await harness.ask(request)
        await harness.clock.advance(.milliseconds(600))
        let model = try #require(harness.presenter.current)
        #expect(model.level == .read && model.duration == .once)
        model.choose(AgentAction.delete)
        #expect(model.level == .delete && model.duration == .minutes15)
        // Once is only this request.
        model.choose(ApprovalDuration.once)
        #expect(model.level == .read && model.duration == .once)
        model.choose(ApprovalDuration.hour1)
        model.choose(AgentAction.update)
        #expect(model.level == .update && model.duration == .hour1 && model.decision == nil)
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest, duration: .hour1, upTo: .update))
    }

    @Test func whatIsNotOfferedCannotBeChosen() async throws {
        let harness = ApprovalHarness(), task = await harness.ask(request(Self.update, access: AgentAccess(read: .allow, update: .ask), on: harness))
        let model = try #require(harness.presenter.current)
        for level in [AgentAction.read, .delete] {
            model.choose(level)
            #expect(model.level == .update && model.duration == .once)
        }
        model.deny()
        _ = await task.value
    }

    @Test func eachOptionSaysWhatItDoes() {
        let harness = ApprovalHarness(), agent = ApprovalContent(request(on: harness)), terminal = ApprovalContent(request(anchor: lastingTerminal, on: harness))
        #expect(agent.durations.map(\.displayName) == ["Once", "For 15 Minutes", "For 30 Minutes", "For 1 Hour", "For 2 Hours", "Until Quit"])
        #expect(agent.explanation(of: .once, upTo: .read) == nil)
        #expect(agent.explanation(of: .hour1, upTo: .delete)?.contains("read, update and delete data in “shop” of “Shop”") == true)
        #expect(agent.explanation(of: .hour1, upTo: .read) == "Lets claude, and what it runs, read data in “shop” of “Shop” without asking you for 1 hour, or until it quits.")
        #expect(agent.explanation(of: .minutes30, upTo: .read)?.contains("for 30 minutes, or until it quits") == true)
        #expect(terminal.explanation(of: .untilQuit, upTo: .read) == "Lets every command in this terminal read data in “shop” of “Shop” without asking you until it closes.")
        #expect(ApprovalDuration.groups.flatMap(\.self) == ApprovalDuration.allCases)
    }
}

extension WindowTests {
    /// The real panel, with the events that the mouse sends.
    @MainActor @Suite
    struct LevelPickerTests {
        /// The segments, by name. The elements of SwiftUI answer these messages without declaring the protocol.
        private func segments(in node: NSObject, depth: Int = 0) -> [String: NSObject] {
            func ask(_ question: String) -> Any? {
                let selector = NSSelectorFromString(question)
                return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
            }
            guard depth < 60 else { return [:] }
            let name = ask("accessibilityLabel").map { ($0 as? NSAttributedString)?.string ?? "\($0)" } ?? ""
            let own = AgentAction.allCases.contains { $0.displayName == name } && ask("accessibilityRole") as? String == "AXButton" ? [name: node] : [:]
            return (ask("accessibilityChildren") as? [NSObject] ?? []).reduce(into: own) { $0.merge(segments(in: $1, depth: depth + 1)) { first, _ in first } }
        }

        private func click(_ action: AgentAction, in panel: NSPanel) async throws {
            let content = try #require(panel.contentView), segment = try #require(segments(in: content)[action.displayName], "\(action) is not there")
            let frame = try #require((segment.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue), point = panel.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                try await Task.sleep(for: .milliseconds(30))
            }
        }

        private func panel(_ statement: String, _ access: AgentAccess) async throws -> (PromptPanel, ApprovalModel) {
            var peer = makePeer()
            peer.anchor = lastingAgent
            let model = ApprovalModel(makeRequest(.query(statement: statement), on: makeConnection(access: access), peer: peer), authenticator: FakeDevice().authenticator(),
                                      time: .system, completion: { _ in })
            let panel = PromptPanel(title: "Test", content: ApprovalView(model, availableHeight: 875), onCancel: {}, onVisibilityChange: { _ in })
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
            // SwiftUI only hears the mouse in a window that is shown. Nobody sees this one.
            panel.delegate = nil
            panel.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
            panel.orderFrontRegardless()
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            return (panel, model)
        }

        @Test func aClickChoosesTheLevel() async throws {
            let (panel, model) = try await panel("SELECT 1", .readWrite), size = panel.frame.size
            defer { panel.close() }
            for (action, duration) in [(AgentAction.update, ApprovalDuration.minutes15), (.delete, .minutes15), (.read, .minutes15)] {
                try await click(action, in: panel)
                #expect(model.level == action && model.duration == duration && model.decision == nil)
            }
            #expect(panel.frame.size == size)
        }

        /// What is denied, what is allowed, and less than the request needs.
        @Test func theOthersDoNothing() async throws {
            for access in [AgentAccess(read: .allow, update: .ask), AgentAccess(read: .ask, update: .ask)] {
                let (panel, model) = try await panel("UPDATE t SET a = 1 WHERE b = 2", access)
                defer { panel.close() }
                for action in [AgentAction.read, .delete] {
                    try await click(action, in: panel)
                    #expect(model.level == .update && model.duration == .once, "\(action) with \(access.summary)")
                }
            }
        }
    }
}
