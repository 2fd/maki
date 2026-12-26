import DBCore
import SwiftUI

extension ConnectionColor {
    /// Contrast of at least 3:1 against surfaces, so that a dot of this colour is visible.
    public var themeColor: ThemeColor {
        switch self {
        case .gray: ThemeColor(0x757B85, 0x9AA1AC)
        case .red: ThemeColor(0xCF3A32, 0xFF7A70)
        case .orange: ThemeColor(0xC25E0A, 0xFFA04D)
        case .yellow: ThemeColor(0x9A7600, 0xEBCB4B)
        case .green: ThemeColor(0x2B8743, 0x5BC878)
        case .teal: ThemeColor(0x0F7F8B, 0x4CC3CF)
        case .blue: ThemeColor(0x2A6CD8, 0x69A5FF)
        case .purple: ThemeColor(0x8045C4, 0xBC92F6)
        case .pink: ThemeColor(0xC73A80, 0xF587B1)
        }
    }

    public var displayName: String { rawValue.capitalized }
}

/// How an environment looks everywhere: always the three parts together, because colour alone is not enough (WIN-1).
public struct EnvironmentStyle: Sendable, Hashable {
    public let label: String
    public let symbol: String
    public let color: ThemeColor

    public init(_ environment: ConnectionEnvironment) {
        label = environment.displayName
        switch environment {
        case .local: (symbol, color) = ("laptopcomputer", Palette.textSecondary)
        case .development: (symbol, color) = ("hammer", Palette.info)
        case .staging: (symbol, color) = ("testtube.2", Palette.warning)
        case .production: (symbol, color) = ("exclamationmark.shield", Palette.danger)
        }
    }
}

/// The environment of a connection as a small label with its symbol.
public struct EnvironmentBadge: View {
    private let style: EnvironmentStyle

    public init(_ environment: ConnectionEnvironment) { style = EnvironmentStyle(environment) }

    public var body: some View {
        PillLabel(text: style.label, symbol: style.symbol, color: style.color)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Environment: \(style.label)")
    }
}

/// On a connection where agents can change or delete data without asking (D3).
public struct DangerousBadge: View {
    public init() {}

    public var body: some View {
        StatusPill("Dangerous", tone: .danger, symbol: "exclamationmark.triangle.fill")
            .fixedSize()
            .help("Agents can change data here without asking you.")
            .accessibilityLabel("Dangerous: agents can change data without asking you")
    }
}

extension AgentAction {
    public var symbol: String {
        switch self {
        case .read: "eye"
        case .update: "pencil"
        case .delete: "trash"
        }
    }
}

/// A tile with two letters, like a chemical element. Easier to tell apart than generic database symbols.
public struct EngineIcon: View {
    private let kind: ServiceKind
    private let size: CGFloat

    public init(_ engine: Engine, size: CGFloat = 20) { self.init(engine.serviceKind, size: size) }

    public init(_ kind: ServiceKind, size: CGFloat = 20) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        let color = Self.color(of: kind)
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color.tint)
            .strokeBorder(color.withAlpha(light: 0.45, dark: 0.5), lineWidth: max(size / 24, 0.75))
            .frame(width: size, height: size)
            .overlay {
                Text(Self.monogram(of: kind))
                    .font(.system(size: size * 0.48, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(kind.displayName)
    }

    nonisolated static func monogram(of kind: ServiceKind) -> String {
        switch kind {
        case .postgres: "Pg"
        case .mysql: "My"
        case .sqlite: "Sq"
        case .d1: "D1"
        case .turso: "Tu"
        case .bigquery: "Bq"
        case .redis: "Rd"
        case .memcached: "Mc"
        case .mongodb: "Mg"
        }
    }

    nonisolated static func color(of kind: ServiceKind) -> ThemeColor {
        switch kind {
        case .postgres: ThemeColor(0x2A5FA8, 0x8DBBF5)
        case .mysql: ThemeColor(0x9A4B00, 0xF5B36B)
        case .sqlite: ThemeColor(0x1F5C75, 0x86C5E0)
        case .d1: ThemeColor(0x9E3A12, 0xFFA27A)
        case .turso: ThemeColor(0x0B6550, 0x62D6B6)
        case .bigquery: ThemeColor(0x3D4DB8, 0xA3B4FF)
        case .redis: ThemeColor(0xB02E2E, 0xFF958D)
        case .memcached: ThemeColor(0x0D6871, 0x6FCBD6)
        case .mongodb: ThemeColor(0x1C6E37, 0x73D08E)
        }
    }
}
