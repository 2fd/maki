import AppKit
import SwiftUI

/// The spacing scale. Every gap and padding uses one of these values.
public enum Spacing {
    /// Between an icon and its label.
    public static let xSmall: CGFloat = 4
    /// Inside controls and rows.
    public static let small: CGFloat = 8
    /// Between related items.
    public static let medium: CGFloat = 12
    /// Around the content of a panel.
    public static let large: CGFloat = 16
    /// Between groups.
    public static let xLarge: CGFloat = 24
}

public enum Metrics {
    /// Height of a row in grids and lists.
    public static let rowHeight: CGFloat = 24
    /// Height of toolbars inside a pane, filter bars and the status bar.
    public static let barHeight: CGFloat = 28
    public static let cornerRadius: CGFloat = 6
}

@MainActor
public enum Typography {
    public static let data = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    public static let dataItalic = NSFont(descriptor: data.fontDescriptor.withSymbolicTraits(.italic), size: 12) ?? data
    /// Row and line numbers.
    static let gutter = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    static let gutterEmphasized = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
    static let columnName = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    static let columnType = NSFont.systemFont(ofSize: 10.5, weight: .regular)

    /// `data` for SwiftUI.
    public static let dataFont = Font.system(size: 12, design: .monospaced)
    /// The label of a field, and the title of a group of fields.
    public static let labelFont = Font.system(size: 11, weight: .medium)
}
