import AppKit
import SwiftUI

/// A colour with a light and a dark value. Use it as a `ShapeStyle` in SwiftUI and through `nsColor` in AppKit.
public struct ThemeColor: ShapeStyle, Sendable, Hashable {
    struct RGB: Sendable, Hashable {
        var red, green, blue: Double

        init(_ hex: UInt32) {
            red = Double((hex >> 16) & 0xFF) / 255
            green = Double((hex >> 8) & 0xFF) / 255
            blue = Double(hex & 0xFF) / 255
        }

        func nsColor(alpha: Double) -> NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    }

    let light: RGB, dark: RGB
    let lightAlpha: Double, darkAlpha: Double
    public let nsColor: NSColor

    init(_ light: UInt32, _ dark: UInt32) {
        self.init(light: RGB(light), dark: RGB(dark), lightAlpha: 1, darkAlpha: 1)
    }

    private init(light: RGB, dark: RGB, lightAlpha: Double, darkAlpha: Double) {
        self.light = light
        self.dark = dark
        self.lightAlpha = lightAlpha
        self.darkAlpha = darkAlpha
        let lightColor = light.nsColor(alpha: lightAlpha), darkColor = dark.nsColor(alpha: darkAlpha)
        nsColor = NSColor(name: nil) { $0.isDark ? darkColor : lightColor }
    }

    public var color: Color { Color(nsColor: nsColor) }

    public func resolve(in environment: EnvironmentValues) -> Color { color }

    /// The same colour as a translucent wash behind text.
    public var tint: ThemeColor { withAlpha(light: 0.13, dark: 0.15) }

    func withAlpha(light lightAlpha: Double, dark darkAlpha: Double) -> ThemeColor {
        ThemeColor(light: light, dark: dark, lightAlpha: lightAlpha, darkAlpha: darkAlpha)
    }

    public static func == (left: ThemeColor, right: ThemeColor) -> Bool {
        (left.light, left.dark, left.lightAlpha, left.darkAlpha) == (right.light, right.dark, right.lightAlpha, right.darkAlpha)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(light)
        hasher.combine(dark)
        hasher.combine(lightAlpha)
        hasher.combine(darkAlpha)
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}
