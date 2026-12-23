import AppKit
import DBCore
import Testing
@testable import DBApp
@testable import DBConnectionsUI

/// Where Edit > Paste goes (CON-1).
@MainActor @Suite(.timeLimit(.minutes(1)))
struct PasteTests {
    private enum Focus { case none, list, listSearch, form, formField }

    private static let url = "postgres://ada:hunter2@db.example.com/shop", libpq = "host=db.example.com password=hunter2"

    private func router(_ app: AppFixture, _ focus: Focus, clipboard: String?) -> PasteRouter {
        let window = NSWindow(), field = NSTextView()
        window.isReleasedWhenClosed = false
        window.contentView = field
        window.makeFirstResponder([.listSearch, .formField].contains(focus) ? field : nil)
        return PasteRouter(connections: app.services.connections, keyWindow: { focus == .none ? nil : (window, [.form, .formField].contains(focus)) }, clipboard: { clipboard })
    }

    @Test func aConnectionStringOpensTheForm() async throws {
        for (focus, text) in [(Focus.list, Self.url), (.listSearch, Self.url), (.listSearch, Self.libpq), (.form, Self.url), (.form, Self.libpq), (.formField, Self.url), (.list, "ftp://nothing")] {
            let app = try await AppFixture(), router = router(app, focus, clipboard: text)
            #expect(router.canRoute, "\(focus) \(text)")
            #expect(router.route() && app.services.connections.form != nil, "\(focus) \(text)")
        }
    }

    @Test func everythingElseIsForTheWindow() async throws {
        let cases: [(Focus, String?)] = [(.none, Self.url), (.list, nil), (.list, "hello"), (.listSearch, "hello"), (.listSearch, "ftp://nothing"), (.form, "ftp://nothing"), (.formField, Self.libpq)]
        for (focus, text) in cases {
            let app = try await AppFixture(), router = router(app, focus, clipboard: text)
            #expect(!router.canRoute && !router.route() && app.services.connections.form == nil, "\(focus) \(text ?? "nothing")")
        }
    }

    /// Outside of its window, a connection string is only text.
    @Test func theAppHasNothingToRouteWithoutItsWindow() async throws {
        let app = try await AppFixture()
        #expect(!app.services.pasteRouter.canRoute)
    }
}
