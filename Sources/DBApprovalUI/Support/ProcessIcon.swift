import AppKit
import DBAgent
import DBDesign
import SwiftUI

/// Who asks: the logo of an agent, with the app where it runs in the corner. Without a logo, the icon of its app or of the one where it runs, and
/// without any of them, a symbol for command line tools.
struct ProcessIcon: View {
    /// The agent, or the app itself.
    let process: PeerProcess?
    /// The outermost one: a terminal, or an app that runs agents, such as Orca or Conductor.
    let host: PeerProcess?
    let size: CGFloat

    var body: some View {
        Group {
            if let logo = process.flatMap(AgentLogo.init), let image = logo.image {
                tile(Color(nsColor: NSColor(srgbRed: CGFloat(logo.color >> 16 & 0xFF) / 255, green: CGFloat(logo.color >> 8 & 0xFF) / 255, blue: CGFloat(logo.color & 0xFF) / 255, alpha: 1)))
                    .overlay { Image(nsImage: image).resizable().interpolation(.high).padding(size * 0.22) }
                    .overlay(alignment: .bottomTrailing) {
                        if let app = Self.application(of: host) { icon(of: app).frame(width: size * 0.46, height: size * 0.46).offset(x: size * 0.1, y: size * 0.1) }
                    }
            } else if let app = Self.application(of: process) ?? Self.application(of: host) {
                icon(of: app)
            } else {
                tile(Palette.surfaceAlternate)
                    .overlay { Image(systemName: "terminal").font(.system(size: size * 0.42)).foregroundStyle(Palette.textSecondary) }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func icon(of app: String) -> some View { Image(nsImage: NSWorkspace.shared.icon(forFile: app)).resizable().interpolation(.high) }

    /// With the space around that the icons of the apps have. A black one needs the line to be seen in the dark.
    private func tile(_ fill: some ShapeStyle) -> some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous).fill(fill).strokeBorder(Palette.outline.opacity(0.6), lineWidth: 1).padding(size * 0.06)
    }

    private static func application(of process: PeerProcess?) -> String? { process?.path.flatMap(bundlePath) }

    /// The outermost bundle, because apps have others inside.
    static func bundlePath(of path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.firstIndex { $0.hasSuffix(".app") }.map { parts[...$0].joined(separator: "/") }
    }
}
