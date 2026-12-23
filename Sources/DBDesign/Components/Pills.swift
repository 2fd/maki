import SwiftUI

/// The meaning of a coloured element. Always shown together with text or a symbol.
public enum Tone: Sendable, Hashable, CaseIterable {
    case neutral, info, success, warning, danger

    public var color: ThemeColor {
        switch self {
        case .neutral: Palette.textSecondary
        case .info: Palette.info
        case .success: Palette.success
        case .warning: Palette.warning
        case .danger: Palette.danger
        }
    }

    public var symbol: String {
        switch self {
        case .neutral: "circle"
        case .info: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .danger: "xmark.octagon"
        }
    }
}

/// A short state, such as `Connected` or `Writes data`.
public struct StatusPill: View {
    private let text: String
    private let tone: Tone
    private let symbol: String?

    /// `symbol` replaces the one of the tone.
    public init(_ text: String, tone: Tone = .neutral, symbol: String? = nil) {
        self.text = text
        self.tone = tone
        self.symbol = symbol
    }

    public var body: some View {
        PillLabel(text: text, symbol: symbol ?? tone.symbol, color: tone.color)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }
}

/// A count or a very short tag next to a title.
public struct Badge: View {
    private let text: String
    private let tone: Tone

    public init(_ text: String, tone: Tone = .neutral) {
        self.text = text
        self.tone = tone
    }

    public init(_ count: Int, tone: Tone = .neutral) { self.init(count.formatted(), tone: tone) }

    public var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .foregroundStyle(tone.color)
            .padding(.horizontal, 6)
            .frame(minWidth: 18, minHeight: 16)
            .background(tone.color.tint, in: .capsule)
            .rowBacking(in: .capsule)
    }
}

struct PillLabel: View {
    let text: String
    let symbol: String
    let color: ThemeColor

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, Spacing.small)
        .frame(height: 20)
        .background(color.tint, in: .capsule)
    }
}
