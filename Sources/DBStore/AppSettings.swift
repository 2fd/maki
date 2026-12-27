import DBCore
import Foundation
import Observation

public enum Appearance: String, CaseIterable, Sendable {
    case system, light, dark
}

/// Preferences that do not affect security (SET-1, SET-2, DAT-8). They live in `UserDefaults`, which any process of the user can
/// change: every value is brought into range when it is read. The agent settings (SET-3) belong in `ConnectionVault`.
@MainActor @Observable
public final class AppSettings {
    public static let rowsPerPageRange = 10...10_000
    public static let editorFontSizeRange = 9.0...36.0
    public static let tabWidthRange = 1...8

    private struct Values: Equatable {
        var appearance = Appearance.system
        var rowsPerPage = 500
        var confirmsDiscardingChanges = true
        var confirmsStoppingQueries = true
        var checksForUpdates = true
        var editorFontName: String?
        var editorFontSize = 13.0
        var tabWidth = 4
        var valueFormat = ValueFormat()
    }

    private var values: Values
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var values = Values()
        if let name = defaults.string(forKey: "appearance"), let appearance = Appearance(rawValue: name) { values.appearance = appearance }
        if let rows = defaults.object(forKey: "rowsPerPage") as? Int { values.rowsPerPage = rows.clamped(to: Self.rowsPerPageRange) }
        if let confirms = defaults.object(forKey: "confirmsDiscardingChanges") as? Bool { values.confirmsDiscardingChanges = confirms }
        if let confirms = defaults.object(forKey: "confirmsStoppingQueries") as? Bool { values.confirmsStoppingQueries = confirms }
        if let checks = defaults.object(forKey: "checksForUpdates") as? Bool { values.checksForUpdates = checks }
        values.editorFontName = defaults.string(forKey: "editorFontName")
        if let size = defaults.object(forKey: "editorFontSize") as? Double, size.isFinite {
            values.editorFontSize = size.clamped(to: Self.editorFontSizeRange)
        }
        if let width = defaults.object(forKey: "tabWidth") as? Int { values.tabWidth = width.clamped(to: Self.tabWidthRange) }
        if let format = defaults.string(forKey: "dateFormat").flatMap(ValueFormat.Date.init) { values.valueFormat.date = format }
        if let format = defaults.string(forKey: "timeFormat").flatMap(ValueFormat.Time.init) { values.valueFormat.time = format }
        if let format = defaults.string(forKey: "numberFormat").flatMap(ValueFormat.Number.init) { values.valueFormat.number = format }
        self.values = values
    }

    // MARK: General

    public var appearance: Appearance {
        get { values.appearance }
        set { set(\.appearance, to: newValue, key: "appearance", stored: newValue.rawValue) }
    }
    public var rowsPerPage: Int {
        get { values.rowsPerPage }
        set {
            let rows = newValue.clamped(to: Self.rowsPerPageRange)
            set(\.rowsPerPage, to: rows, key: "rowsPerPage", stored: rows)
        }
    }
    /// Ask before closing something that has unsaved row changes.
    public var confirmsDiscardingChanges: Bool {
        get { values.confirmsDiscardingChanges }
        set { set(\.confirmsDiscardingChanges, to: newValue, key: "confirmsDiscardingChanges", stored: newValue) }
    }
    /// Ask before closing something whose query is still running.
    public var confirmsStoppingQueries: Bool {
        get { values.confirmsStoppingQueries }
        set { set(\.confirmsStoppingQueries, to: newValue, key: "confirmsStoppingQueries", stored: newValue) }
    }
    /// Once a day, without being asked (UPD-1).
    public var checksForUpdates: Bool {
        get { values.checksForUpdates }
        set { set(\.checksForUpdates, to: newValue, key: "checksForUpdates", stored: newValue) }
    }

    // MARK: Tables

    /// How the tables show dates, times and numbers (DAT-8).
    public var valueFormat: ValueFormat { values.valueFormat }
    public var dateFormat: ValueFormat.Date {
        get { values.valueFormat.date }
        set { set(\.valueFormat.date, to: newValue, key: "dateFormat", stored: newValue.rawValue) }
    }
    public var timeFormat: ValueFormat.Time {
        get { values.valueFormat.time }
        set { set(\.valueFormat.time, to: newValue, key: "timeFormat", stored: newValue.rawValue) }
    }
    public var numberFormat: ValueFormat.Number {
        get { values.valueFormat.number }
        set { set(\.valueFormat.number, to: newValue, key: "numberFormat", stored: newValue.rawValue) }
    }

    // MARK: Editor

    /// `nil` uses the monospaced system font. The font may no longer be installed.
    public var editorFontName: String? {
        get { values.editorFontName }
        set { set(\.editorFontName, to: newValue, key: "editorFontName", stored: newValue) }
    }
    public var editorFontSize: Double {
        get { values.editorFontSize }
        set {
            let size = newValue.isFinite ? newValue.clamped(to: Self.editorFontSizeRange) : Values().editorFontSize
            set(\.editorFontSize, to: size, key: "editorFontSize", stored: size)
        }
    }
    public var tabWidth: Int {
        get { values.tabWidth }
        set {
            let width = newValue.clamped(to: Self.tabWidthRange)
            set(\.tabWidth, to: width, key: "tabWidth", stored: width)
        }
    }

    private func set<Value>(_ keyPath: WritableKeyPath<Values, Value>, to value: Value, key: String, stored: Any?) {
        values[keyPath: keyPath] = value
        defaults.set(stored, forKey: key)
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
