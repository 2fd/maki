import AppKit
import DBStore
import SwiftUI
import Testing
@testable import DBConnectionsUI

/// Preferences that disappear with the value.
@MainActor
final class TemporarySettings {
    private let suite = "connections-ui-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    let settings: AppSettings

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        settings = AppSettings(defaults: defaults)
    }

    isolated deinit { defaults.removePersistentDomain(forName: suite) }
}

@MainActor @Suite
struct SettingsTests {
    @Test func theAppearanceMapsToTheOneOfTheApp() {
        #expect(Appearance.system.nsAppearance == nil)
        #expect(Appearance.light.nsAppearance?.name == .aqua)
        #expect(Appearance.dark.nsAppearance?.name == .darkAqua)
    }

    @Test func theFontsOfTheMenuExistAndAreMonospaced() throws {
        let fonts = MonospacedFont.installed()
        #expect(fonts.contains { $0.family == "Menlo" })
        #expect(Set(fonts.map(\.id)).count == fonts.count)
        for font in fonts {
            #expect(!font.family.hasPrefix("."))
            #expect(NSFont(name: font.name, size: 13) != nil, "\(font.name)")
        }
    }
}
