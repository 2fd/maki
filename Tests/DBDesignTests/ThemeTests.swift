import AppKit
import DBCore
import DBLanguage
import Testing
@testable import DBDesign

struct ThemeTests {
    static let texts: [(String, ThemeColor)] = [
        ("text", Palette.text), ("secondary", Palette.textSecondary), ("info", Palette.info), ("success", Palette.success), ("warning", Palette.warning),
        ("danger", Palette.danger), ("keyword", Palette.keyword), ("string", Palette.string), ("number", Palette.number), ("function", Palette.function),
        ("parameter", Palette.parameter),
    ]

    @Test(arguments: texts) func textIsReadableOnEverySurface(name: String, color: ThemeColor) {
        for surface in [Palette.surface, Palette.surfaceAlternate, Palette.surfaceBar, Palette.surfaceSubject] {
            #expect(contrast(color.light, surface.light) >= 4.5, "\(name) in light mode")
            #expect(contrast(color.dark, surface.dark) >= 4.5, "\(name) in dark mode")
        }
    }

    @Test(arguments: Tone.allCases) func pillsAndMarkedRowsAreReadable(tone: Tone) {
        // Pills have text of their colour; rows and cells have the text of the data.
        for (text, isLight) in [(tone.color.light, true), (tone.color.dark, false)] {
            let tint = tone.color.tint
            let surface = isLight ? Palette.surfaceAlternate.light : Palette.surfaceAlternate.dark
            let background = blend(isLight ? tint.light : tint.dark, over: surface, alpha: isLight ? tint.lightAlpha : tint.darkAlpha)
            #expect(contrast(text, background) >= 4.5, "\(tone) \(isLight ? "light" : "dark")")
            #expect(contrast(isLight ? Palette.text.light : Palette.text.dark, background) >= 4.5)
            #expect(contrast(isLight ? Palette.textSecondary.light : Palette.textSecondary.dark, background) >= 4.5, "NULL over \(tone)")
        }
    }

    @Test(arguments: ServiceKind.allCases) func engineTilesAreReadable(kind: ServiceKind) {
        let color = EngineIcon.color(of: kind)
        #expect(contrast(color.light, blend(color.light, over: Palette.surfaceBar.light, alpha: color.tint.lightAlpha)) >= 4.5)
        #expect(contrast(color.dark, blend(color.dark, over: Palette.surfaceBar.dark, alpha: color.tint.darkAlpha)) >= 4.5)
    }

    @Test(arguments: ConnectionColor.allCases) func connectionColoursAreVisible(color: ConnectionColor) {
        #expect(contrast(color.themeColor.light, Palette.surface.light) >= 3)
        #expect(contrast(color.themeColor.dark, Palette.surfaceBar.dark) >= 3)
        #expect(contrast(Palette.outline.light, Palette.surface.light) >= 3)
        #expect(contrast(Palette.outline.dark, Palette.surfaceBar.dark) >= 3)
    }

    @Test func environmentsAndEnginesAreToldApartWithoutColour() {
        let styles = ConnectionEnvironment.allCases.map(EnvironmentStyle.init)
        #expect(Set(styles.map(\.label)).count == styles.count)
        #expect(Set(styles.map(\.symbol)).count == styles.count)
        #expect(Set(ServiceKind.allCases.map(EngineIcon.monogram)).count == ServiceKind.allCases.count)
        #expect(EnvironmentStyle(.production).color == Palette.danger)
    }

    @Test func everySymbolExists() {
        let symbols = ConnectionEnvironment.allCases.map { EnvironmentStyle($0).symbol } + Tone.allCases.map(\.symbol)
            + ["document.on.document", "pencil", "circle.slash", "character.cursor.ibeam", "key.fill", "chevron.up", "scissors", "eye.trianglebadge.exclamationmark",
               "textformat", "function", "tablecells", "eye", "rectangle.split.3x1", "folder", "cylinder", "chevron.right"]
        for symbol in symbols { #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)") }
    }

    @Test @MainActor func coloursFollowTheAppearance() throws {
        for (name, expected) in [(NSAppearance.Name.aqua, Palette.text.light), (.darkAqua, Palette.text.dark)] {
            var red: CGFloat?
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance { red = Palette.text.nsColor.usingColorSpace(.sRGB)?.redComponent }
            #expect(abs(try #require(red) - expected.red) < 0.01)
        }
    }

    // MARK: WCAG 2.1

    private func contrast(_ first: ThemeColor.RGB, _ second: ThemeColor.RGB) -> Double {
        let values = [luminance(first), luminance(second)].sorted()
        return (values[1] + 0.05) / (values[0] + 0.05)
    }

    private func luminance(_ color: ThemeColor.RGB) -> Double {
        let linear = [color.red, color.green, color.blue].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }

    private func blend(_ top: ThemeColor.RGB, over bottom: ThemeColor.RGB, alpha: Double) -> ThemeColor.RGB {
        var result = bottom
        result.red = top.red * alpha + bottom.red * (1 - alpha)
        result.green = top.green * alpha + bottom.green * (1 - alpha)
        result.blue = top.blue * alpha + bottom.blue * (1 - alpha)
        return result
    }
}
