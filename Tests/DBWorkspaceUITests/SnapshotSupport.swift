import AppKit
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// Suites that use windows run one test at a time: they share the main thread and wait for SwiftUI.
@MainActor @Suite(.serialized)
struct WindowTests {}

/// Writes the view in light and dark to `$DEV_OUT/snapshots`, and checks that something was drawn.
@MainActor
func snapshot(_ name: String, size: CGSize, in workspace: WorkspaceModel, sourceLocation: SourceLocation = #_sourceLocation, @ViewBuilder _ view: () -> some View) async throws {
    for dark in [false, true] {
        let png = await SnapshotRenderer.png(of: view().environment(workspace), size: size, dark: dark, after: .milliseconds(350))
        try save(png, as: "\(name)-\(dark ? "dark" : "light")", sourceLocation: sourceLocation)
    }
}

func save(_ png: Data, as name: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(filePath: environment["DEV_OUT"] ?? environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory)
        .appending(path: "snapshots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let image = try #require(NSBitmapImageRep(data: png), sourceLocation: sourceLocation)
    #expect(image.distinctColors(limit: 8) >= 8, "\(name) looks blank", sourceLocation: sourceLocation)
    try png.write(to: folder.appending(path: "\(name).png"))
}

private extension NSBitmapImageRep {
    func distinctColors(limit: Int) -> Int {
        var colors = Set<UInt32>()
        guard let bytes = bitmapData else { return 0 }
        let step = bitsPerPixel / 8
        for row in stride(from: 0, to: pixelsHigh, by: 2) {
            for column in stride(from: 0, to: pixelsWide, by: 2) {
                let pixel = bytes + row * bytesPerRow + column * step
                colors.insert(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
                if colors.count >= limit { return colors.count }
            }
        }
        return colors.count
    }
}


/// A window with its title bar and toolbar that is never shown.
@MainActor
final class HiddenWindow {
    let window: NSWindow

    init(_ view: some View, size: CGSize, dark: Bool = false) {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let controller = NSHostingController(rootView: view.frame(width: size.width, height: size.height))
        controller.sceneBridgingOptions = [.toolbars, .title]
        window.contentViewController = controller
        window.setContentSize(size)
        window.layoutIfNeeded()
    }

    func png() -> Data {
        guard let frame = window.contentView?.superview,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(frame.bounds.width) * 2, pixelsHigh: Int(frame.bounds.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        bitmap.size = frame.bounds.size
        window.effectiveAppearance.performAsCurrentDrawingAppearance { frame.cacheDisplay(in: frame.bounds, to: bitmap) }
        return bitmap.representation(using: .png, properties: [:]) ?? Data()
    }

    /// How many pixels of a row of a list have each of these colours. In sRGB, as the colours are drawn: `deviceRGB` would change them to the profile of the
    /// screen, if there is one.
    func pixels(of colors: [NSColor], inRow row: Int, of list: NSTableView) throws -> [Int] {
        let frame = try #require(window.contentView?.superview), image = try #require(NSBitmapImageRep(data: png()))
        var rect = list.convert(list.rect(ofRow: row), to: frame).intersection(frame.bounds)
        if !frame.isFlipped { rect.origin.y = frame.bounds.height - rect.maxY }
        var wanted: [(red: Int, green: Int, blue: Int)] = []
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            wanted = colors.compactMap { $0.usingColorSpace(.sRGB) }.map { (Int($0.redComponent * 255), Int($0.greenComponent * 255), Int($0.blueComponent * 255)) }
        }
        let bytes = try #require(image.bitmapData), step = image.bitsPerPixel / 8
        var counts = [Int](repeating: 0, count: wanted.count)
        for y in Int(rect.minY * 2)..<Int(rect.maxY * 2) {
            for x in Int(rect.minX * 2)..<Int(rect.maxX * 2) {
                let pixel = bytes + y * image.bytesPerRow + x * step
                for (index, color) in wanted.enumerated() where abs(Int(pixel[0]) - color.red) + abs(Int(pixel[1]) - color.green) + abs(Int(pixel[2]) - color.blue) < 12 { counts[index] += 1 }
            }
        }
        return counts
    }
}

/// Drives the real views of a hidden window with the keyboard.
extension NSWindow {
    static func hidden(_ fixture: Fixture) async throws -> NSWindow {
        let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 700))
        try await Task.sleep(for: .milliseconds(200))
        return hidden.window
    }

    func keyEvent(_ key: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                                      context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }

    /// The arrows of a real keyboard come with these two flags.
    func press(_ key: String, code: UInt16) throws { sendEvent(try keyEvent(key, code: code, (123...126).contains(code) ? [.numericPad, .function] : [])) }

    /// The first view of a kind with this name for VoiceOver.
    func view<View: NSView>(_ type: View.Type, named name: String) throws -> View {
        try #require(contentView?.views(type).first { $0.accessibilityLabel() == name })
    }
}

extension NSView {
    func views<View: NSView>(_ type: View.Type) -> [View] { subviews.flatMap { (($0 as? View).map { [$0] } ?? []) + $0.views(type) } }
}
