import AppKit
import DBDesign
import Foundation
import SwiftUI

/// Writes each screen to `<name>-light.png` and `<name>-dark.png`.
@MainActor
final class Studio {
    let folder: URL
    /// For the files of the screens. It goes away with the studio.
    let scratch: URL
    private(set) var count = 0
    private let filter: String?

    init(folder: URL, only filter: String?) throws {
        self.folder = folder
        self.filter = filter
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        scratch = folder.appending(path: ".scratch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    isolated deinit { try? FileManager.default.removeItem(at: scratch) }

    /// Preparing a screen takes longer than drawing it.
    func wants(_ prefix: String) -> Bool { filter.map { prefix.contains($0) || $0.hasPrefix(prefix) } ?? true }

    /// A view alone. Without a size, the one that it asks for.
    func draw(_ name: String, size: CGSize? = nil, @ViewBuilder _ view: () -> some View) async throws {
        guard isWanted(name) else { return }
        let view = view()
        for dark in [false, true] {
            let fitting = size ?? NSHostingView(rootView: view).fittingSize
            try save(await SnapshotRenderer.png(of: view, size: fitting, dark: dark, after: .milliseconds(400)), name, dark)
        }
    }

    /// A view in a window, with its title bar and its toolbar.
    /// - Parameter prepare: runs once, with the window on its way.
    func drawWindow(_ name: String, size: CGSize, _ view: some View, prepare: (NSWindow) async throws -> Void = { _ in }) async throws {
        guard isWanted(name) else { return }
        for dark in [false, true] {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let controller = NSHostingController(rootView: view.frame(width: size.width, height: size.height))
            controller.sceneBridgingOptions = [.toolbars, .title]
            window.contentViewController = controller
            window.setContentSize(size)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
            if !dark {
                try await prepare(window)
                try await Task.sleep(for: .milliseconds(300))
            }
            try save(window.png(), name, dark)
        }
    }

    private func isWanted(_ name: String) -> Bool { filter.map(name.contains) ?? true }

    private func save(_ png: Data?, _ name: String, _ dark: Bool) throws {
        guard let png, !png.isEmpty else { throw Problem("“\(name)” could not be drawn.") }
        try png.write(to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
        count += 1
    }
}

extension NSWindow {
    /// The whole window, title bar included, at twice its size. The sidebar has black rows: on screen macOS blends them with what is
    /// behind the window, which a bitmap does not have.
    func png() -> Data? {
        guard let frame = contentView?.superview,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(frame.bounds.width) * 2, pixelsHigh: Int(frame.bounds.height) * 2, bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = frame.bounds.size
        effectiveAppearance.performAsCurrentDrawingAppearance { frame.cacheDisplay(in: frame.bounds, to: bitmap) }
        return bitmap.representation(using: .png, properties: [:])
    }

    /// Gives the keyboard to the table with that name for VoiceOver.
    func focusTable(_ name: String) throws {
        guard let table = contentView?.descendants(NSTableView.self).first(where: { $0.accessibilityLabel() == name }) else { throw Problem("There is no table “\(name)”.") }
        makeFirstResponder(table)
    }

    /// Moves the selection of a table as a person does. The models do not offer another way in.
    func pressDown(times: Int = 1) {
        for _ in 0..<times {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: windowNumber, context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125) else { return }
            sendEvent(event)
        }
    }
}

private extension NSView {
    func descendants<Kind: NSView>(_ kind: Kind.Type) -> [Kind] { subviews.flatMap { (($0 as? Kind).map { [$0] } ?? []) + $0.descendants(kind) } }
}
