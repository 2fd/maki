import AppKit
import DBLanguage

/// The colours of the app. Text colours have a contrast of at least 4.5:1 on `surface`, `surfaceAlternate` and their own `tint`.
///
/// Interactive elements use the accent colour of the system; the status colours below never mark something as clickable.
public enum Palette {
    // MARK: Text and surfaces

    public static let text = ThemeColor(0x1E1E20, 0xE8E8EA)
    /// Labels, types, row numbers: everything that supports the data.
    public static let textSecondary = ThemeColor(0x5F6066, 0xB0B1B8)
    /// Background of data and code.
    public static let surface = ThemeColor(0xFFFFFF, 0x1E1E1E)
    public static let surfaceAlternate = ThemeColor(0xF4F5F5, 0x292929)
    /// Headers, gutters and bars around the data.
    public static let surfaceBar = ThemeColor(0xF7F7F8, 0x262627)
    /// What a question is about, apart from the bars around it: darker than them in light, and lighter in dark. A `tint` over it needs `surfaceBar` between them.
    public static let surfaceSubject = ThemeColor(0xE8E8EB, 0x353538)
    /// Lines between things. Decorative: never the only sign of a control.
    public static let separator = ThemeColor(0xE2E2E4, 0x3A3A3C)
    /// The outline of a field or a control.
    public static let outline = ThemeColor(0x87888E, 0x7D7E85)

    // MARK: Status

    public static let info = ThemeColor(0x1B5FBF, 0x82B7FF)
    public static let success = ThemeColor(0x1C6E37, 0x73D08E)
    public static let warning = ThemeColor(0x8A5000, 0xF2B35E)
    public static let danger = ThemeColor(0xB3261E, 0xFF948B)

    // MARK: Syntax

    public static func syntax(_ kind: HighlightToken.Kind) -> ThemeColor {
        switch kind {
        case .keyword: keyword
        case .string: string
        case .number: number
        case .comment: textSecondary
        case .identifier: text
        case .function: function
        case .operator: textSecondary
        case .parameter: parameter
        case .invalid: danger
        }
    }

    static let keyword = ThemeColor(0x8427A8, 0xD9A5F2)
    static let string = ThemeColor(0x1C6E37, 0x8AD39C)
    static let number = ThemeColor(0x1B5FBF, 0x8ABCFA)
    static let function = ThemeColor(0x8A5000, 0xE8B871)
    static let parameter = ThemeColor(0x0D6871, 0x6FCBD6)
}
