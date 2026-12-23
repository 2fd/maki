import DBCore
import DBDesign
import SwiftUI

/// The type of a key. All the badges of a list have the same width, so that the names line up.
struct KeyTypeBadge: View {
    let type: KeyType
    /// Where there is little room, also the longest names take only this.
    var width: CGFloat?

    var body: some View {
        Text(width == nil ? type.tag : type.shortTag)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(type.color)
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(width: width, height: 15)
            .background(type.color.tint, in: .rect(cornerRadius: 4))
            .rowBacking(in: .rect(cornerRadius: 4))
            .accessibilityLabel(type.noun)
    }
}

/// The time that a key has left. It goes on by itself.
struct ExpiryText: View {
    enum Style { case compact, sentence }

    let expiry: Expiry
    let style: Style

    var body: some View {
        // A list with many keys does not need to move every second.
        TimelineView(.periodic(from: .now, by: style == .compact ? 15 : 1)) { Text(Self.text(expiry, style, at: $0.date)) }
    }

    static func text(_ expiry: Expiry, _ style: Style, at now: Date) -> String {
        switch (style, expiry, expiry.remaining(at: now)) {
        case (.compact, _, let left?): left == .zero ? "Expired" : left.compactText
        case (.compact, .unknown, _): "?"
        case (.compact, _, nil): "–"
        case (.sentence, _, let left?): left == .zero ? "Expired" : "Expires in \(left.remainingText)"
        case (.sentence, .unknown, _): "Expiration unknown"
        case (.sentence, _, nil): "Does not expire"
        }
    }
}
