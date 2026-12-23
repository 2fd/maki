import Testing
@testable import DBApprovalUI

/// Who has the front before, during and after a question (APR-1, APR-6).
@MainActor
struct FocusTests {
    private let foreground = FakeForeground()
    private var focus: FocusKeeper { foreground.focus }

    /// Longer than any wait of the keeper.
    private func wait() async throws { try await Task.sleep(for: .milliseconds(400)) }

    @Test func theFrontGoesBackToTheAppOfTheUser() async throws {
        focus.remember()
        focus.activate()
        focus.activate()
        #expect(foreground.isActive && foreground.requests == 1)
        focus.restore()
        try await eventually("the front goes back") { foreground.returns == 1 }
        #expect(!foreground.isActive)
        // Once.
        focus.restore()
        try await wait()
        #expect(foreground.returns == 1)
    }

    /// Unlocking for an agent is followed by its request, and one request by the next one.
    @Test func theNextQuestionKeepsTheFront() async throws {
        focus.remember()
        focus.activate()
        focus.restore()
        focus.remember()
        try await wait()
        #expect(foreground.isActive && foreground.returns == 0)
        focus.restore()
        try await eventually("the front goes back") { foreground.returns == 1 }
    }

    @Test func aUserWhoWentElsewhereStaysThere() async throws {
        focus.remember()
        focus.restore()
        try await wait()
        #expect(foreground.returns == 0)
        // Nor does the app give away the front that it already had.
        foreground.isActive = true
        focus.remember()
        focus.restore()
        try await wait()
        #expect(foreground.isActive && foreground.returns == 0)
    }

    /// For example a click on "Deny", which also asks for the front.
    @Test func anActivationThatComesLateIsGivenBackToo() async throws {
        foreground.allowsActivation = false
        focus.remember()
        focus.activate()
        focus.restore()
        try await wait()
        foreground.isActive = true
        try await eventually("the front goes back") { foreground.returns == 1 }
    }
}
