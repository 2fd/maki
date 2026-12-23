import AppKit
import Foundation
import SwiftUI
import Testing
@testable import DBDesign

/// Writes the view in light and dark to `$DEV_OUT/snapshots`, and checks that something was drawn.
@MainActor
func snapshot(_ name: String, size: CGSize, sourceLocation: SourceLocation = #_sourceLocation, @ViewBuilder _ view: () -> some View) async throws {
    for dark in [false, true] {
        let png = await SnapshotRenderer.png(of: view(), size: size, dark: dark, after: .milliseconds(100))
        try save(png, as: "\(name)-\(dark ? "dark" : "light")", width: size.width, sourceLocation: sourceLocation)
    }
}

func save(_ png: Data, as name: String, width: CGFloat, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(filePath: environment["DEV_OUT"] ?? environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory)
        .appending(path: "snapshots", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let image = try #require(NSBitmapImageRep(data: png), sourceLocation: sourceLocation)
    #expect(image.pixelsWide == Int(width) * 2, sourceLocation: sourceLocation)
    #expect(image.distinctColors(limit: 8) >= 8, "\(name) looks blank", sourceLocation: sourceLocation)
    try png.write(to: folder.appending(path: "\(name).png"))
}

extension NSBitmapImageRep {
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

extension NSView {
    /// First view of a type, in depth.
    func descendant<View: NSView>(_ type: View.Type) -> View? {
        if let view = self as? View { return view }
        for subview in subviews { if let view = subview.descendant(type) { return view } }
        return nil
    }

    func descendants<View: NSView>(_ type: View.Type) -> [View] { subviews.flatMap { ($0 as? View).map { [$0] } ?? $0.descendants(type) } }
}

/// Suites that use windows run one test at a time: they share the main thread and wait for SwiftUI.
@MainActor @Suite(.serialized)
struct WindowTests {}
