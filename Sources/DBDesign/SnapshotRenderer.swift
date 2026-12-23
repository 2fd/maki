import AppKit
import SwiftUI

/// Draws a view to a PNG without showing anything on screen. Needs neither a visible window nor screen recording permission.
@MainActor
public enum SnapshotRenderer {
    /// Draws the view as it is after its first layout. Empty data only if the size is empty.
    public static func png(of view: some View, size: CGSize, dark: Bool) -> Data {
        let window = OffscreenWindow(view, size: size, dark: dark)
        // One turn of the run loop: SwiftUI lets views of AppKit finish their layout there.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return window.png()
    }

    /// Lets the tasks of the view work for a while first, for screens that load their content.
    public static func png(of view: some View, size: CGSize, dark: Bool, after delay: Duration) async -> Data {
        let window = OffscreenWindow(view, size: size, dark: dark)
        try? await Task.sleep(for: delay)
        return window.png()
    }
}

/// A window that is never ordered in, with a view that fills it.
@MainActor
struct OffscreenWindow {
    let window: NSWindow
    private let content: NSView

    init(_ view: some View, size: CGSize, dark: Bool) {
        let frame = NSRect(origin: .zero, size: size)
        let content = NSHostingView(rootView: view.frame(width: size.width, height: size.height).environment(\.colorScheme, dark ? .dark : .light))
        window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = content
        content.frame = frame
        self.content = content
        window.layoutIfNeeded()
    }

    func png() -> Data {
        window.layoutIfNeeded()
        let size = content.bounds.size
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return Data() }
        bitmap.size = size
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                NSColor.windowBackgroundColor.setFill()
                content.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            content.cacheDisplay(in: content.bounds, to: bitmap)
        }
        return bitmap.representation(using: .png, properties: [:]) ?? Data()
    }
}
