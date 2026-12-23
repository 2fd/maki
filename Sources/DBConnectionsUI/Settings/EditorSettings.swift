import AppKit
import DBDesign
import DBStore
import SwiftUI

/// Settings > Editor (SET-2).
public struct EditorSettings: View {
    @Bindable private var settings: AppSettings
    @State private var fonts = MonospacedFont.installed()

    public init(_ settings: AppSettings) { self.settings = settings }

    public var body: some View {
        Form {
            Section {
                Picker("Font", selection: $settings.editorFontName) {
                    Text("System monospaced").tag(String?.none)
                    Divider()
                    ForEach(fonts) { Text($0.family).tag(String?.some($0.name)) }
                    if let missing = missingFont { Text("\(missing) (not installed)").tag(String?.some(missing)) }
                }
                LabeledContent("Size") {
                    NumberField(label: "Font size", value: fontSize, step: 1)
                }
                LabeledContent("Tab width") {
                    NumberField(label: "Tab width in spaces", value: $settings.tabWidth, step: 1)
                }
            } footer: {
                if missingFont != nil { SectionNote("The system font is used until the chosen one is installed again.") }
            }
            Section("Preview") {
                QueryEditor(text: .constant(Self.sample), selection: .constant(0..<0), language: .sql(.postgres), style: style)
                    .frame(height: 132)
                    .accessibilityLabel("Preview of the editor")
            }
        }
        .formStyle(.grouped)
    }

    private var style: EditorStyle {
        EditorStyle(fontName: settings.editorFontName, fontSize: settings.editorFontSize, tabWidth: settings.tabWidth)
    }

    private var fontSize: Binding<Int> {
        Binding(get: { Int(settings.editorFontSize.rounded()) }, set: { settings.editorFontSize = Double($0) })
    }

    private var missingFont: String? {
        settings.editorFontName.flatMap { name in fonts.contains { $0.name == name } ? nil : name }
    }

    private static let sample = """
        -- Orders of the last month
        SELECT u.name, count(*) AS orders
        FROM users u
        \tJOIN orders o ON o.user_id = u.id
        WHERE o.total > 100.50 AND u.status = 'active'
        GROUP BY u.name;
        """
}

/// A fixed-width family, by the PostScript name of its regular face, which is what the settings store.
struct MonospacedFont: Identifiable, Hashable {
    let family: String
    let name: String
    var id: String { name }

    @MainActor
    static func installed() -> [MonospacedFont] {
        let manager = NSFontManager.shared
        let families = Set((manager.availableFontNames(with: .fixedPitchFontMask) ?? []).compactMap { NSFont(name: $0, size: 12)?.familyName })
        return families
            // Families that start with a dot are private to the system.
            .filter { !$0.hasPrefix(".") }
            .compactMap { family in
                manager.font(withFamily: family, traits: [], weight: 5, size: 12).map { MonospacedFont(family: family, name: $0.fontName) }
            }
            .sorted { $0.family.localizedStandardCompare($1.family) == .orderedAscending }
    }
}
