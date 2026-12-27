import AppKit
import DBAgent
import DBCore
import Foundation
import Testing
@testable import DBApprovalUI

/// Approving with a click, when the settings say so (APR-5).
@MainActor
struct ButtonTests {
    @Test func aClickApprovesWhatWasShownWithoutTheSensor() async throws {
        let harness = ApprovalHarness(method: .button), request = harness.request("SELECT * FROM orders"), answer = await harness.ask(request)
        await harness.clock.advance(.milliseconds(600))
        let model = try #require(harness.presenter.current)
        model.choose(.once)
        #expect(model.canAllow && model.decision == nil)
        model.allow()
        #expect(await answer.value == .approved(digest: request.digest))
        #expect(harness.device.methods.isEmpty && harness.presenter.current == nil)
        // Late clicks change nothing.
        model.allow()
        #expect(!model.canAllow && harness.presenter.dismissals == 1)
    }

    /// The second click of a double one falls on the next request.
    @Test func eachRequestWaitsBeforeItTakesAClick() async throws {
        let harness = ApprovalHarness(method: .button)
        let answers = [await harness.ask(harness.request("SELECT 1")), await harness.ask(harness.request("SELECT 2"))]
        for answer in answers {
            let model = try #require(harness.presenter.current)
            model.allow()
            await harness.clock.advance(.milliseconds(599))
            model.allow()
            #expect(!model.canAllow && model.decision == nil)
            await harness.clock.advance(.milliseconds(1))
            model.allow()
            guard case .approved = await answer.value else { throw Timeout(description: "It was not approved") }
            await settle()
        }
    }

    /// The requester chooses when a request goes away and the next one takes its place.
    @Test func aReplacementWaitsLonger() async throws {
        let harness = ApprovalHarness(method: .button), first = await harness.ask(harness.request("SELECT 1"))
        await harness.clock.advance(.seconds(1))
        first.cancel()
        _ = await first.value
        let second = await harness.ask(harness.request("DELETE FROM t")), model = try #require(harness.presenter.current)
        await harness.clock.advance(.milliseconds(1_999))
        #expect(model.isReplacement && !model.canAllow)
        await harness.clock.advance(.milliseconds(1))
        #expect(model.canAllow)
        model.deny()
        #expect(await second.value == .denied(.deniedByUser))
    }

    @Test func whatCannotBeSeenCannotBeAllowed() async throws {
        let harness = ApprovalHarness(method: .button), answer = await harness.ask(harness.request()), model = try #require(harness.presenter.current)
        await harness.clock.advance(.seconds(1))
        model.visibilityChanged(false)
        #expect(!model.canAllow)
        await harness.clock.advance(.seconds(1))
        model.allow()
        #expect(model.decision == nil)
        // The whole pause again.
        model.visibilityChanged(true)
        await harness.clock.advance(.milliseconds(599))
        #expect(!model.canAllow)
        await harness.clock.advance(.milliseconds(1))
        #expect(model.canAllow)
        model.deny()
        _ = await answer.value
    }

    @Test func itExpiresAndIsWithdrawnAsAlways() async throws {
        let harness = ApprovalHarness(method: .button), answer = await harness.ask(harness.request(limit: 30)), model = try #require(harness.presenter.current)
        await harness.clock.advance(.seconds(31))
        #expect(await answer.value == .denied(.expired))
        model.allow()
        #expect(model.decision == .denied(.expired))
    }

    /// The user chose Touch ID, and this Mac does not have it now.
    @Test(arguments: [BiometryProblem.notAvailable, .notEnrolled, .disconnected])
    func withoutTouchIDTheButtonTakesItsPlace(_ problem: BiometryProblem) async throws {
        let harness = ApprovalHarness()
        harness.device.problem = problem
        let request = harness.request(), answer = await harness.ask(request), model = try #require(harness.presenter.current)
        #expect(model.method == .button && !model.canAllow)
        await harness.clock.advance(.milliseconds(600))
        // The looks for the sensor every second do not start the pause again.
        await harness.clock.advance(.milliseconds(2_500))
        #expect(model.canAllow && model.unavailableProblem == nil)
        model.allow()
        #expect(await answer.value == .approved(digest: request.digest) && harness.device.methods.isEmpty)
    }

    /// With the request on the screen.
    @Test func theLidDecidesWhatApproves() async throws {
        let harness = ApprovalHarness(), request = harness.request(), answer = await harness.ask(request), model = try #require(harness.presenter.current)
        await harness.clock.advance(.milliseconds(600))
        #expect(model.method == .touchID && harness.device.isSensorOn)
        harness.device.problem = .notAvailable
        try harness.device.answer(.unavailable(.notAvailable))
        await settle()
        model.allow()
        #expect(model.method == .button && !model.canAllow && model.decision == nil, "The button has a pause of its own")
        await harness.clock.advance(.milliseconds(600))
        #expect(model.canAllow)
        harness.device.problem = nil
        await harness.clock.advance(.milliseconds(500))
        model.allow()
        #expect(model.method == .touchID && !model.canAllow && model.decision == nil)
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
        #expect(await answer.value == .approved(digest: request.digest))
    }

    /// macOS can stop the sensor over and over, also because of another program. Touch ID is still there, so a click is not enough.
    @Test func aSensorThatOnlyStopsDoesNotLeaveTheButton() async throws {
        let harness = ApprovalHarness(), answer = await harness.ask(harness.request()), model = try #require(harness.presenter.current)
        for _ in 0..<SensorMachine.maximumCancellations {
            await harness.clock.advance(.milliseconds(600))
            try harness.device.answer(.cancelled)
            await settle()
        }
        #expect(model.flow.phase == .passwordOffered(.notAvailable) && model.method == .touchID)
        await harness.clock.advance(.seconds(3))
        model.allow()
        #expect(model.decision == nil)
        model.deny()
        _ = await answer.value
    }

    @Test func withTouchIDTheButtonDoesNothing() async throws {
        let harness = ApprovalHarness(), answer = await harness.ask(harness.request()), model = try #require(harness.presenter.current)
        await harness.clock.advance(.seconds(1))
        model.allow()
        #expect(!model.canAllow && model.decision == nil)
        model.deny()
        _ = await answer.value
    }
}

extension WindowTests {
    /// The real panel, with the events that the mouse and the keyboard send.
    @MainActor @Suite
    struct AllowButtonTests {
        /// The buttons of the panel, by name. The elements of SwiftUI answer these messages without declaring the protocol.
        private func buttons(in node: NSObject, depth: Int = 0) -> [String: NSObject] {
            func ask(_ question: String) -> Any? {
                let selector = NSSelectorFromString(question)
                return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
            }
            guard depth < 60 else { return [:] }
            let name = ["accessibilityLabel", "accessibilityTitle"].compactMap { ask($0).map { ($0 as? NSAttributedString)?.string ?? "\($0)" } }.first { !$0.isEmpty } ?? ""
            let own = ask("accessibilityRole") as? String == "AXButton" ? [name: node] : [:]
            return (ask("accessibilityChildren") as? [NSObject] ?? []).reduce(into: own) { $0.merge(buttons(in: $1, depth: depth + 1)) { first, _ in first } }
        }

        private func panel(_ method: ApprovalMethod) async throws -> (PromptPanel, ApprovalModel) {
            let model = ApprovalModel(makeRequest(), authenticator: FakeDevice().authenticator(), method: method, time: .system, completion: { _ in })
            let panel = PromptPanel(title: "Test", content: ApprovalView(model, availableHeight: 875), onCancel: {}, onVisibilityChange: { _ in })
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
            panel.delegate = nil
            panel.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
            panel.orderFrontRegardless()
            model.visibilityChanged(true)
            panel.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            return (panel, model)
        }

        @Test func itIsAtTheRightOfDenyAndNoKeyPressesIt() async throws {
            let (panel, model) = try await panel(.button)
            defer { panel.close() }
            try await eventually("the button is on") { model.canAllow }
            panel.contentView?.layoutSubtreeIfNeeded()
            let found = buttons(in: try #require(panel.contentView))
            func frame(_ name: String) throws -> CGRect {
                let button = try #require(found[name], "\(name) is not there")
                return try #require((button.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue)
            }
            let allow = try frame("Allow"), deny = try frame("Deny")
            #expect(allow.minX >= deny.maxX && abs(allow.midY - deny.midY) < 1 && panel.frame.contains(allow))

            for (text, code) in [("\r", 36), (" ", 49), ("\t", 48), (" ", 49), ("\r", 36), ("a", 0)] as [(String, UInt16)] {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    panel.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                                  context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(model.decision == nil)

            let point = panel.convertPoint(fromScreen: CGPoint(x: allow.midX, y: allow.midY))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                try await Task.sleep(for: .milliseconds(30))
            }
            guard case .approved = model.decision else { throw Timeout(description: "The click did not approve") }
        }

        @Test func withTouchIDItIsNotThere() async throws {
            let (panel, _) = try await panel(.touchID)
            defer { panel.close() }
            let found = buttons(in: try #require(panel.contentView))
            #expect(found["Deny"] != nil && found["Allow"] == nil)
        }
    }
}
