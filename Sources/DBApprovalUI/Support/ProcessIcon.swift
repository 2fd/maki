import AppKit
import DBAgent
import DBDesign
import SwiftUI

/// The icon of the app that a process belongs to, or a symbol for command line tools.
struct ProcessIcon: View {
    let process: PeerProcess?
    let size: CGFloat

    var body: some View {
        Group {
            if let bundle = process?.path.flatMap(Self.bundlePath) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundle)).resizable().interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Palette.surfaceAlternate)
                    .strokeBorder(Palette.outline, lineWidth: 1)
                    .padding(size * 0.06)
                    .overlay { Image(systemName: "terminal").font(.system(size: size * 0.42)).foregroundStyle(Palette.textSecondary) }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// The outermost bundle, because apps have others inside.
    static func bundlePath(of path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.firstIndex { $0.hasSuffix(".app") }.map { parts[...$0].joined(separator: "/") }
    }
}
