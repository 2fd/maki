import AppKit
import DBCore
import DBDesign
import DBStore
import SwiftUI

/// Settings > General (SET-1).
public struct GeneralSettings<Lock: View, Updates: View>: View {
    @Bindable private var settings: AppSettings
    private let lock: Lock
    private let updates: Updates

    /// - Parameters:
    ///   - lock: rows about locking the app (LOCK-1), shown in a section of their own.
    ///   - updates: the row to look for a new version now (UPD-1). Only prod shows it.
    public init(_ settings: AppSettings, @ViewBuilder lock: () -> Lock, @ViewBuilder updates: () -> Updates) {
        self.settings = settings
        self.lock = lock()
        self.updates = updates()
    }

    public var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(Appearance.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Rows per page") {
                    NumberField(label: "Rows per page", value: $settings.rowsPerPage, step: 100)
                }
            } footer: {
                SectionNote("Bigger pages take longer to load. From \(AppSettings.rowsPerPageRange.lowerBound) to \(AppSettings.rowsPerPageRange.upperBound.formatted()).")
            }
            Section {
                Picker("Dates", selection: $settings.dateFormat) { ForEach(ValueFormat.Date.allCases, id: \.self) { Text($0.displayName).tag($0) } }
                Picker("Times", selection: $settings.timeFormat) { ForEach(ValueFormat.Time.allCases, id: \.self) { Text($0.displayName).tag($0) } }
                Picker("Numbers", selection: $settings.numberFormat) { ForEach(ValueFormat.Number.allCases, id: \.self) { Text($0.displayName).tag($0) } }
            } header: {
                Text("Dates and numbers in tables")
            } footer: {
                SectionNote("Only how tables show them. The inspector has the whole value, and what you edit, copy or export is always as in the database.")
            }
            Section("Ask for confirmation") {
                Toggle("Before discarding unsaved row changes", isOn: $settings.confirmsDiscardingChanges)
                Toggle("Before closing something while its query runs", isOn: $settings.confirmsStoppingQueries)
            }
            Section("Lock") { lock }
            // Nightly has no releases (UPD-9).
            if AppIdentity.channel == .prod {
                Section("Updates") {
                    Toggle(isOn: $settings.checksForUpdates) {
                        Text("Check for updates automatically")
                        Text("Asks GitHub once a day, without data about you or your connections. Nothing is installed until you choose it.")
                    }
                    updates
                }
            }
        }
        .formStyle(.grouped)
    }
}

extension Appearance {
    var displayName: String { rawValue.capitalized }

    /// For `NSApplication.appearance`, which also reaches sheets, panels and menus. `nil` follows the system.
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// A number to type or to change in steps. `AppSettings` brings it into range.
struct NumberField: View {
    let label: String
    @Binding var value: Int
    let step: Int

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            TextField(label, value: $value, format: .number)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .labelsHidden()
                .accessibilityLabel(label)
                .frame(width: 72)
            Stepper(label, value: $value, step: step).labelsHidden().accessibilityLabel(label)
        }
    }
}

struct SectionNote: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}
