import DBCore
import DBStore
import Foundation
import Observation
import Synchronization
import Testing

@MainActor @Suite final class AppSettingsTests {
    private let suite = "dbstore-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }
    isolated deinit { defaults.removePersistentDomain(forName: suite) }

    @Test func startsWithSensibleValues() {
        let settings = AppSettings(defaults: defaults)
        #expect(settings.appearance == .system)
        #expect(settings.rowsPerPage == 500)
        #expect(settings.confirmsDiscardingChanges && settings.confirmsStoppingQueries && settings.checksForUpdates)
        #expect(settings.editorFontName == nil && settings.editorFontSize == 13 && settings.tabWidth == 4)
        #expect(settings.valueFormat == ValueFormat())
    }

    @Test func remembersChanges() {
        let settings = AppSettings(defaults: defaults)
        settings.appearance = .dark
        settings.rowsPerPage = 200
        settings.confirmsDiscardingChanges = false
        settings.confirmsStoppingQueries = false
        settings.checksForUpdates = false
        settings.editorFontName = "Menlo"
        settings.editorFontSize = 15.5
        settings.tabWidth = 2
        (settings.dateFormat, settings.timeFormat, settings.numberFormat) = (.monthNameDay, .hours12, .period)
        let reopened = AppSettings(defaults: defaults)
        #expect(reopened.appearance == .dark && reopened.rowsPerPage == 200 && !reopened.confirmsDiscardingChanges && !reopened.confirmsStoppingQueries && !reopened.checksForUpdates)
        #expect(reopened.editorFontName == "Menlo" && reopened.editorFontSize == 15.5 && reopened.tabWidth == 2)
        #expect(reopened.valueFormat == ValueFormat(date: .monthNameDay, time: .hours12, number: .period))
        reopened.editorFontName = nil
        #expect(AppSettings(defaults: defaults).editorFontName == nil)
    }

    @Test func bringsValuesIntoRange() {
        let settings = AppSettings(defaults: defaults)
        settings.rowsPerPage = 0
        settings.editorFontSize = .infinity
        settings.tabWidth = 99
        #expect(settings.rowsPerPage == 10 && settings.editorFontSize == 13 && settings.tabWidth == 8)
    }

    @Test func distrustsStoredValues() {
        defaults.set("neon", forKey: "appearance")
        defaults.set(-5, forKey: "rowsPerPage")
        defaults.set("big", forKey: "editorFontSize")
        defaults.set(1e300, forKey: "tabWidth")
        defaults.set([1], forKey: "confirmsDiscardingChanges")
        defaults.set("stardate", forKey: "dateFormat")
        defaults.set(24, forKey: "timeFormat")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.appearance == .system && settings.rowsPerPage == 10 && settings.editorFontSize == 13)
        #expect(settings.tabWidth == 4 && settings.confirmsDiscardingChanges && settings.valueFormat == ValueFormat())
    }

    @Test func viewsAreToldAboutChanges() {
        let settings = AppSettings(defaults: defaults), changed = Mutex(false)
        withObservationTracking { _ = settings.tabWidth } onChange: { changed.withLock { $0 = true } }
        settings.tabWidth = 3
        #expect(changed.withLock { $0 })
    }
}
