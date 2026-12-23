import CoreGraphics
import DBCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The icon: the cylinder that stands for a database, made of three pieces of maki. The nightly one is an uramaki, with the rice outside.
struct AppIcon {
    let channel: AppIdentity.Channel

    /// Every size of an icon file, each one drawn on its own so that the small ones stay sharp.
    func write(to file: URL) throws {
        let data = NSMutableData(), sizes = [16, 32, 128, 256, 512].flatMap { [(points: $0, scale: 1), (points: $0, scale: 2)] }
        guard let destination = CGImageDestinationCreateWithData(data, UTType.icns.identifier as CFString, sizes.count, nil) else { throw Problem("The icon could not be encoded.") }
        for size in sizes {
            // The resolution tells 32 pixels at normal size from 16 points at twice their size.
            let resolution = [kCGImagePropertyDPIWidth: 72 * size.scale, kCGImagePropertyDPIHeight: 72 * size.scale]
            CGImageDestinationAddImage(destination, try image(pixels: size.points * size.scale), resolution as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { throw Problem("The icon could not be encoded.") }
        try (data as Data).write(to: file)
    }

    func image(pixels: Int) throws -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Problem("The icon could not be drawn.") }
        // Everything is measured on the grid of macOS icons: 1024 points, with a tile of 824 in the middle.
        let canvas = IconCanvas(context: context, scale: CGFloat(pixels) / 1024)
        context.scaleBy(x: canvas.scale, y: canvas.scale)
        let isSmall = pixels <= 64
        drawTile(in: canvas, isSmall: isSmall)
        MakiStack(canvas: canvas, isSmall: isSmall, isInsideOut: channel == .nightly).draw()
        guard let image = context.makeImage() else { throw Problem("The icon could not be drawn.") }
        return image
    }

    private func drawTile(in canvas: IconCanvas, isSmall: Bool) {
        let tile = CGRect(x: 100, y: 100, width: 824, height: 824), shape = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
        canvas.fill(shape, 0x101828, shadow: (10, 24, 0x000000, 0.32))
        canvas.context.addPath(shape)
        canvas.context.clip()
        switch channel {
        case .prod:
            canvas.gradient(in: tile, [(0, 0x5C93D6), (1, 0x1D458C)])
            if !isSmall { drawWaves(in: canvas) }
        case .nightly:
            canvas.gradient(in: tile, [(0, 0x4A3FA0), (1, 0x17113F)])
            for (x, y, radius) in [(226, 800, 11), (322, 866, 7), (790, 850, 12), (856, 742, 8), (196, 636, 7), (848, 560, 6), (690, 884, 6)] as [(CGFloat, CGFloat, CGFloat)] {
                canvas.fill(CGPath(ellipseIn: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2), transform: nil), 0xFFFFFF, alpha: 0.9)
            }
        }
    }

    /// Seigaiha, the waves of Japanese porcelain.
    private func drawWaves(in canvas: IconCanvas) {
        let radius: CGFloat = 84
        for row in 0..<14 {
            for column in 0..<8 {
                let center = CGPoint(x: 100 + CGFloat(column * 2 - row % 2) * radius, y: 60 + CGFloat(row) * radius * 0.72)
                for size in [1, 0.68, 0.36] as [CGFloat] {
                    let arc = CGMutablePath()
                    arc.addArc(center: center, radius: radius * size, startAngle: .pi * 0.13, endAngle: .pi * 0.87, clockwise: false)
                    canvas.stroke(arc, 0xFFFFFF, alpha: 0.13, width: 5)
                }
            }
        }
    }
}

/// Drawing in hexadecimal colours.
struct IconCanvas {
    let context: CGContext
    /// Shadows ignore the scale of the context, so they need it.
    let scale: CGFloat

    typealias Shadow = (down: CGFloat, blur: CGFloat, color: UInt32, alpha: CGFloat)

    func fill(_ path: CGPath, _ color: UInt32, alpha: CGFloat = 1, shadow: Shadow? = nil) {
        context.saveGState()
        if let shadow { context.setShadow(offset: CGSize(width: 0, height: -shadow.down * scale), blur: shadow.blur * scale, color: Self.color(shadow.color, shadow.alpha)) }
        context.addPath(path)
        context.setFillColor(Self.color(color, alpha))
        context.fillPath()
        context.restoreGState()
    }

    func stroke(_ path: CGPath, _ color: UInt32, alpha: CGFloat = 1, width: CGFloat) {
        context.addPath(path)
        context.setStrokeColor(Self.color(color, alpha))
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.strokePath()
    }

    func clip(to path: CGPath, _ draw: () -> Void) {
        context.saveGState()
        context.addPath(path)
        context.clip()
        draw()
        context.restoreGState()
    }

    func gradient(in box: CGRect, _ stops: [(CGFloat, UInt32)], horizontally: Bool = false, alphas: [CGFloat]? = nil) {
        let colors = stops.enumerated().map { Self.color($1.1, alphas?[$0] ?? 1) }
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: stops.map(\.0)) else { return }
        context.drawLinearGradient(gradient, start: CGPoint(x: box.minX, y: box.maxY), end: horizontally ? CGPoint(x: box.maxX, y: box.maxY) : CGPoint(x: box.minX, y: box.minY), options: [])
    }

    private static func color(_ hex: UInt32, _ alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
